import Foundation
import Network
import XCTest
@testable import NativeCore

private final class DrainValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value?
    func setOnce(_ newValue: Value) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard value == nil else { return false }
        value = newValue; return true
    }
    func get() -> Value? { lock.lock(); defer { lock.unlock() }; return value }
}

// Deliberately hold the provider after cancellation. A drain that merely cancels
// and removes its Task handles will finish too early and fail this fixture.
private actor HeldMediaProvider {
    let began: XCTestExpectation
    let cancelled: XCTestExpectation
    private var releaseRequested = false
    private var exitContinuation: CheckedContinuation<Void, Never>?
    private(set) var entered = false
    private(set) var exited = false

    init(began: XCTestExpectation, cancelled: XCTestExpectation) {
        self.began = began; self.cancelled = cancelled
    }
    func read(count: Int) async throws -> Data {
        entered = true; began.fulfill()
        do {
            try await Task.sleep(nanoseconds: 10_000_000_000)
        } catch {
            guard Task.isCancelled else { throw error }
            cancelled.fulfill()
            if !releaseRequested {
                await withCheckedContinuation { exitContinuation = $0 }
            }
            exited = true
            throw CancellationError()
        }
        throw NativeMediaFailure.unavailable
    }
    func release() {
        releaseRequested = true
        exitContinuation?.resume(); exitContinuation = nil
    }
}

final class MediaDrainTests: XCTestCase {
    private func start(_ source: NativeMediaSource) async throws -> URL {
        let ready = expectation(description: "Synthetic listener starts")
        let result = DrainValue<Result<URL, Error>>()
        source.start { value in
            if result.setOnce(value) { ready.fulfill() }
        }
        await fulfillment(of: [ready], timeout: 3)
        return try XCTUnwrap(result.get()).get()
    }

    private func assertListenerClosed(_ url: URL) async throws {
        let port = try XCTUnwrap(url.port.flatMap { UInt16(exactly: $0) }.flatMap(NWEndpoint.Port.init(rawValue:)))
        let checked = expectation(description: "Stopped listener refuses a new connection")
        let accepted = DrainValue<Bool>()
        let probe = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        probe.stateUpdateHandler = { [weak probe] state in
            let didAccept: Bool
            switch state {
            case .ready: didAccept = true
            case .failed, .waiting: didAccept = false
            default: return
            }
            if accepted.setOnce(didAccept) { checked.fulfill() }
            probe?.cancel()
        }
        probe.start(queue: DispatchQueue(label: "test.media-drain.closed-probe"))
        defer { probe.cancel() }
        await fulfillment(of: [checked], timeout: 3)
        XCTAssertEqual(accepted.get(), false, "Drain returned while the listener still accepted TCP connections")
    }

    func testStopAndDrainBeforeStartFinishesAndCannotStartLater() async throws {
        let source = try NativeMediaSource(size: 64, maximumSeconds: 10) { _, count in
            Data(repeating: 0, count: count)
        }
        defer { source.stop() }
        let drained = expectation(description: "Unstarted source drains")
        Task { await source.stopAndDrain(); drained.fulfill() }
        await fulfillment(of: [drained], timeout: 2)

        let rejected = expectation(description: "Stopped source cannot open a listener")
        let result = DrainValue<Result<URL, Error>>()
        source.start { value in
            if result.setOnce(value) { rejected.fulfill() }
        }
        await fulfillment(of: [rejected], timeout: 2)
        switch try XCTUnwrap(result.get()) {
        case .success: XCTFail("A drained source unexpectedly restarted")
        case .failure(let error): XCTAssertTrue(error is CancellationError)
        }
    }

    func testStartedSourceWithoutConnectionsDrainsIdempotently() async throws {
        let source = try NativeMediaSource(size: 64, maximumSeconds: 10) { _, count in
            Data(repeating: 0, count: count)
        }
        defer { source.stop() }
        let url = try await start(source)
        let first = expectation(description: "First empty drain finishes")
        let second = expectation(description: "Concurrent empty drain finishes")
        source.stop()
        Task { await source.stopAndDrain(); first.fulfill() }
        Task { await source.stopAndDrain(); second.fulfill() }
        await fulfillment(of: [first, second], timeout: 3)
        try await assertListenerClosed(url)
    }

    func testStopThenDrainWaitsForCancelledProviderAndClosesConnection() async throws {
        let began = expectation(description: "GET enters the synthetic provider")
        let cancelled = expectation(description: "Provider receives task cancellation")
        let provider = HeldMediaProvider(began: began, cancelled: cancelled)
        let source = try NativeMediaSource(size: 64, maximumSeconds: 10) { _, count in
            try await provider.read(count: count)
        }
        defer { source.stop() }
        let url = try await start(source)
        let port = try XCTUnwrap(url.port.flatMap { UInt16(exactly: $0) }.flatMap(NWEndpoint.Port.init(rawValue:)))
        let client = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        let closed = expectation(description: "Existing peer observes EOF or connection error")
        let closeOnce = DrainValue<Bool>()
        let queue = DispatchQueue(label: "test.media-drain.client")
        @Sendable func receiveUntilClosed() {
            client.receive(minimumIncompleteLength: 1, maximumLength: 8192) { _, _, end, error in
                if end || error != nil {
                    if closeOnce.setOnce(true) { closed.fulfill() }
                } else { receiveUntilClosed() }
            }
        }
        client.stateUpdateHandler = { [weak client] state in
            if case .ready = state {
                let request = "GET \(url.path) HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n"
                client?.send(content: Data(request.utf8), completion: .contentProcessed { _ in })
                receiveUntilClosed()
            }
        }
        client.start(queue: queue)
        defer { client.stateUpdateHandler = nil; client.cancel() }
        await fulfillment(of: [began], timeout: 3)
        guard await provider.entered else { await provider.release(); return }

        // Exercise the regression sequence: stop() used to erase the Task table,
        // so a later stopAndDrain() could mistakenly see no outstanding work.
        source.stop()
        await fulfillment(of: [cancelled], timeout: 2)
        let drainStarted = expectation(description: "Drain waiters start")
        drainStarted.expectedFulfillmentCount = 2
        let drained = expectation(description: "Both drains finish after provider exit")
        drained.expectedFulfillmentCount = 2
        let firstFinished = DrainValue<Bool>()
        let secondFinished = DrainValue<Bool>()
        Task {
            drainStarted.fulfill(); await source.stopAndDrain()
            _ = firstFinished.setOnce(true); drained.fulfill()
        }
        Task {
            drainStarted.fulfill(); await source.stopAndDrain()
            _ = secondFinished.setOnce(true); drained.fulfill()
        }
        await fulfillment(of: [drainStarted], timeout: 2)
        // The provider stays behind an explicit gate, not an elapsed-time delay.
        // This short yield lets both broken early-return paths become observable.
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(firstFinished.get(), "First drain returned before provider cleanup completed")
        XCTAssertNil(secondFinished.get(), "Second drain returned before provider cleanup completed")

        await provider.release()
        await fulfillment(of: [drained, closed], timeout: 3)
        let providerExited = await provider.exited
        XCTAssertTrue(providerExited)
        XCTAssertEqual(firstFinished.get(), true); XCTAssertEqual(secondFinished.get(), true)
        try await assertListenerClosed(url)
    }
}
