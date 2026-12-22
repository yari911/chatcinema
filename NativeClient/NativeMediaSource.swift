// Loopback only. Provider receives bounded byte ranges, never arbitrary filesystem paths.
import Foundation
import Network

private actor SyntheticPacer {
    private var delivered = 0
    private var next = Date()
    func wait(count: Int) async throws {
        delivered += count
        guard delivered > 32768 else { return }
        let slot = max(Date(), next); next = slot.addingTimeInterval(1.1)
        let delay = slot.timeIntervalSinceNow
        if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
    }
}

final class NativeMediaSource: @unchecked Sendable {
    typealias Provider = @Sendable (Int64, Int) async throws -> Data
    private let queue = DispatchQueue(label: "local.prototype.native-source")
    private let listener: NWListener
    private let provider: Provider
    private let size: Int64
    private let path: String
    private let contentType: String
    private let began = Date()
    private let maximumSeconds: TimeInterval
    private let testPace: Bool
    private let pacer = SyntheticPacer()
    private var stopped = false
    private var started = false
    private var listenerTerminal = false
    private var readyCalled = false
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var connectionTaskIDs: [ObjectIdentifier: UUID] = [:]
    private var drainWaiters: [CheckedContinuation<Void, Never>] = []
    private var sends = 0
    private var lastSendElapsed: TimeInterval = 0
    private var bodySends = 0
    private var lastBodyElapsed: TimeInterval = 0
    private var providerFailureCode = 0
    private var providerFailureCategory = 0
    private var providerFailureStage = 0
    private var providerFailureReason = 0
    private var requests = 0
    private var lastRequestElapsed: TimeInterval = 0

    init(size: Int64, maximumSeconds: TimeInterval = 900, testPace: Bool = false, fileExtension: String = "",
         contentType: String = "application/octet-stream", provider: @escaping Provider) throws {
        guard size > 0, size <= 9_007_199_254_740_991,
              maximumSeconds > 0, maximumSeconds <= 14400 else { throw NativeMediaFailure.invalidRange }
        guard ["", "srt", "ass"].contains(fileExtension),
              ["application/octet-stream", "text/plain; charset=utf-8"].contains(contentType) else { throw NativeMediaFailure.invalidRange }
        self.path = "/media/" + UUID().uuidString + "/" + (fileExtension.isEmpty ? "video" : "subtitle." + fileExtension)
        self.contentType = contentType
        self.size = size; self.provider = provider; self.maximumSeconds = maximumSeconds; self.testPace = testPace
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start(_ completion: @escaping @Sendable (Result<URL, Error>) -> Void) {
        queue.async { self.startOnQueue(completion) }
    }
    private func startOnQueue(_ completion: @escaping @Sendable (Result<URL, Error>) -> Void) {
        guard !started, !stopped else { completion(.failure(CancellationError())); return }
        started = true
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .cancelled, .failed:
                self.listenerTerminal = true
                self.finishDrainsIfPossible()
            default: break
            }
            guard !self.readyCalled else { return }
            switch state {
            case .ready:
                self.readyCalled = true
                guard !self.stopped else { completion(.failure(CancellationError())); return }
                guard let port = self.listener.port,
                      let url = URL(string: "http://127.0.0.1:\(port.rawValue)\(self.path)") else {
                    completion(.failure(NativeMediaFailure.unavailable)); return
                }
                completion(.success(url))
            case .failed(let error): self.readyCalled = true; completion(.failure(error))
            case .cancelled: self.readyCalled = true; completion(.failure(CancellationError()))
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self, !self.stopped, Date().timeIntervalSince(self.began) < self.maximumSeconds,
                  self.connections.count < 4 else { connection.cancel(); return }
            let id = ObjectIdentifier(connection); self.connections[id] = connection
            connection.stateUpdateHandler = { [weak self, weak connection] state in
                guard let self else { return }
                switch state {
                case .failed:
                    if let taskID = self.connectionTaskIDs[id] { self.tasks[taskID]?.cancel() }
                    connection?.cancel()
                case .cancelled:
                    if let taskID = self.connectionTaskIDs[id] { self.tasks[taskID]?.cancel() }
                    self.connections.removeValue(forKey: id)
                    self.finishDrainsIfPossible()
                default: break
                }
            }
            connection.start(queue: self.queue)
            self.receive(connection, collected: Data())
        }
        listener.start(queue: queue)
        queue.asyncAfter(deadline: .now() + maximumSeconds) { [weak self] in self?.stopOnQueue() }
    }
    func stop() { queue.async { self.stopOnQueue() } }
    // A cancellation request is not a completed provider operation. Retain each
    // task until its completion observer has awaited value, even after stop().
    func stopAndDrain() async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.drainWaiters.append(continuation)
                self.stopOnQueue()
            }
        }
    }
    private func stopOnQueue() {
        stopped = true; listener.cancel()
        if !started { listenerTerminal = true }
        for task in tasks.values { task.cancel() }
        for connection in connections.values { connection.cancel() }
        finishDrainsIfPossible()
    }
    private func finishDrainsIfPossible() {
        guard stopped, listenerTerminal, connections.isEmpty, tasks.isEmpty else { return }
        let waiters = drainWaiters; drainWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
    func statistics() async -> [String: Double] {
        await withCheckedContinuation { c in queue.async {
            c.resume(returning: ["provider_error_stage": Double(self.providerFailureStage), "provider_error_reason": Double(self.providerFailureReason), "provider_error_code": Double(self.providerFailureCode), "provider_error_category": Double(self.providerFailureCategory), "requests": Double(self.requests), "sends": Double(self.sends),
                                 "last_request_seconds": self.lastRequestElapsed,
                                 "last_send_seconds": self.lastSendElapsed,
                                 "body_sends": Double(self.bodySends), "last_body_seconds": self.lastBodyElapsed])
        } }
    }
    private func receive(_ connection: NWConnection, collected: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, end, error in
            guard let self, !self.stopped else { connection.cancel(); return }
            var all = collected; if let data { all.append(data) }
            guard all.count <= 8192 else { connection.cancel(); return }
            if let text = String(data: all, encoding: .utf8), text.contains("\r\n\r\n") {
                let id = ObjectIdentifier(connection)
                let taskID = UUID()
                self.requests += 1; self.lastRequestElapsed = Date().timeIntervalSince(self.began)
                let task = Task { [self] in
                    do { try await self.respond(connection, request: text) } catch {
                        let e = error as NSError
                        let category = e.domain == "ChatCinema.Telegram" ? 1 : (error is CancellationError ? 3 : 2)
                        self.queue.async { self.providerFailureCode = e.code; self.providerFailureCategory = category; self.providerFailureStage = e.userInfo["file_stage"] as? Int ?? 0; self.providerFailureReason = e.userInfo["file_reason"] as? Int ?? 0 }
                    }
                    connection.cancel()
                }
                self.tasks[taskID] = task
                self.connectionTaskIDs[id] = taskID
                Task { [weak self] in
                    await task.value
                    guard let self else { return }
                    self.queue.async {
                        self.tasks.removeValue(forKey: taskID)
                        if self.connectionTaskIDs[id] == taskID {
                            self.connectionTaskIDs.removeValue(forKey: id)
                        }
                        self.finishDrainsIfPossible()
                    }
                }
            } else if !end && error == nil { self.receive(connection, collected: all) }
            else { connection.cancel() }
        }
    }
    private func respond(_ connection: NWConnection, request: String) async throws {
        let lines = request.components(separatedBy: "\r\n")
        let first = (lines.first ?? "").split(separator: " ")
        guard first.count == 3, String(first[1]) == path, ["GET", "HEAD"].contains(String(first[0])) else {
            try await send(connection, bytes: Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)); return
        }
        let rangeHeaders = lines.filter { $0.lowercased().hasPrefix("range:") }
        let range: NativeHTTPRange
        do {
            guard rangeHeaders.count <= 1 else { throw NativeMediaFailure.invalidRange }
            range = try NativeHTTPRange.parse(size: size, method: String(first[0]),
                         header: rangeHeaders.first.map { String($0.dropFirst(6)).trimmingCharacters(in: .whitespaces) })
        } catch {
            try await send(connection, bytes: Data("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(size)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)); return
        }
        var header = "HTTP/1.1 \(range.partial ? "206 Partial Content" : "200 OK")\r\nContent-Type: \(contentType)\r\nAccept-Ranges: bytes\r\nContent-Length: \(range.count)\r\nCache-Control: no-store\r\nConnection: close\r\n"
        if range.partial { header += "Content-Range: bytes \(range.offset)-\(range.offset+range.count-1)/\(size)\r\n" }
        try await send(connection, bytes: Data((header+"\r\n").utf8))
        if first[0] == "HEAD" { return }
        var position = range.offset
        let end = range.offset + range.count
        while position < end {
            try Task.checkCancellation()
            guard Date().timeIntervalSince(began) < maximumSeconds else { throw NativeMediaFailure.unavailable }
            let count = Int(min(Int64(testPace ? 4096 : NativeRangeReader.maximumChunk), end-position))
            let data = try await provider(position, count)
            guard data.count == count else { throw NativeMediaFailure.malformedReply }
            if testPace { try await pacer.wait(count: data.count) }
            try await send(connection, bytes: data, payload: true)
            position += Int64(count)
        }
    }
    private func send(_ connection: NWConnection, bytes: Data, payload: Bool = false) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            connection.send(content: bytes, completion: .contentProcessed { error in
                if let error { c.resume(throwing: error) }
                else { self.queue.async { self.sends += 1; self.lastSendElapsed = Date().timeIntervalSince(self.began); if payload { self.bodySends += 1; self.lastBodyElapsed = self.lastSendElapsed } }; c.resume() }
            })
        }
    }
}
