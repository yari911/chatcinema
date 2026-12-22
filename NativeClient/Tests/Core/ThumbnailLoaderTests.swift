import XCTest
@testable import NativeCore

private actor ThumbnailTransport: TDJSONTransport {
    struct Snapshot {
        var downloads: [Int32] = []
        var priorities: [Int] = []
        var limits: [Int64] = []
        var requests = 0
        var maximumActive = 0
    }
    private var result = Snapshot()
    private var active = 0
    private var blocked = false
    private var failures = Set<Int32>()
    private var lengths: [Int32: Int64] = [:]
    func setBlocked(_ value: Bool) { blocked = value }
    func fail(_ id: Int32) { failures.insert(id) }
    func allow(_ id: Int32) { failures.remove(id) }
    func snapshot() -> Snapshot { result }
    func close() async { }
    func request(_ object: [String: Any]) async throws -> [String: Any] {
        result.requests += 1
        let id = (object["file_id"] as? NSNumber)?.int32Value ?? 0
        switch object["@type"] as? String {
        case "downloadFile":
            result.downloads.append(id)
            result.priorities.append(object["priority"] as? Int ?? 0)
            let length = (object["limit"] as? NSNumber)?.int64Value ?? 0
            result.limits.append(length)
            active += 1; result.maximumActive = max(result.maximumActive, active)
            defer { active -= 1 }
            while blocked { try await Task.sleep(nanoseconds: 1_000_000) }
            if failures.contains(id) { throw NativeMediaFailure.unavailable }
            lengths[id] = length
            return ["@type": "file", "id": id]
        case "getFileDownloadedPrefixSize":
            return ["@type": "fileDownloadedPrefixSize", "size": lengths[id] ?? 0]
        case "readFilePart":
            let count = object["count"] as? Int ?? 0
            return ["@type": "data", "data": Data(repeating: UInt8(id % 256), count: count).base64EncodedString()]
        default: throw NativeMediaFailure.unavailable
        }
    }
}

@MainActor final class ThumbnailLoaderTests: XCTestCase {
    private func item(_ thumbnailID: Int32 = 8, bytes: Int64 = 64) -> NativeVideoItem {
        NativeVideoItem(chatID: -100123, messageID: Int64(thumbnailID), fileID: 7,
            byteCount: 1_000_000, title: "fixture.mp4", mimeType: "video/mp4",
            thumbnail: NativeThumbnail(fileID: thumbnailID, byteCount: bytes, width: 320, height: 180))
    }
    private func waitForDownload(_ transport: ThumbnailTransport) async throws {
        for _ in 0..<1000 {
            if !(await transport.snapshot()).downloads.isEmpty { return }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTFail("Fixture download never started")
    }
    func testOnlyIndependentThumbnailFileIsFetchedAtLowPriority() async throws {
        let transport = ThumbnailTransport(); let loader = NativeThumbnailLoader(transport: transport)
        let bytes = try await loader.data(for: item())
        XCTAssertEqual(bytes, Data(repeating: 8, count: 64))
        let observed = await transport.snapshot()
        XCTAssertEqual(observed.downloads, [8]); XCTAssertEqual(observed.priorities, [1])
        XCTAssertEqual(observed.limits, [64]); XCTAssertEqual(observed.requests, 3)
    }
    func testAbsentInvalidAndVideoFileThumbnailNeverDownload() async throws {
        let transport = ThumbnailTransport(); let loader = NativeThumbnailLoader(transport: transport)
        var absent = item(); absent.thumbnail = nil
        var oversized = item(); oversized.thumbnail = .init(fileID: 8, byteCount: 64, width: 2049, height: 180)
        for invalid in [absent, oversized, item(7), item(0), item(8, bytes: 0), item(8, bytes: 524_289)] {
            let bytes = try await loader.data(for: invalid)
            XCTAssertNil(bytes)
        }
        let observed = await transport.snapshot(); XCTAssertEqual(observed.requests, 0)
    }
    func testConcurrentDuplicateRequestsAndLaterReadsReuseOneDownload() async throws {
        let transport = ThumbnailTransport(); let loader = NativeThumbnailLoader(transport: transport)
        async let first = loader.data(for: item())
        async let second = loader.data(for: item())
        let values = try await (first, second)
        XCTAssertEqual(values.0, values.1)
        let again = try await loader.data(for: item())
        XCTAssertEqual(again, values.0)
        let observed = await transport.snapshot()
        XCTAssertEqual(observed.downloads, [8]); XCTAssertEqual(observed.requests, 3)
    }
    func testFailuresDoNotAutomaticallyRetryOnNextVisibleRequest() async throws {
        let transport = ThumbnailTransport(); await transport.fail(8)
        let loader = NativeThumbnailLoader(transport: transport)
        for _ in 0..<2 {
            do { _ = try await loader.data(for: item()); XCTFail("Failed thumbnail accepted") }
            catch NativeMediaFailure.unavailable { }
            catch { /* The range adapter preserves a safe NSError for the first failure. */ }
        }
        let observed = await transport.snapshot(); XCTAssertEqual(observed.downloads, [8])
    }
    func testExplicitRefreshRetriesOnlyFailedArtwork() async throws {
        let transport = ThumbnailTransport(); let loader = NativeThumbnailLoader(transport: transport)
        _ = try await loader.data(for: item(9))
        await transport.fail(8)
        do { _ = try await loader.data(for: item(8)); XCTFail("Failure hidden") } catch { }
        await transport.allow(8)
        loader.retryFailed()
        _ = try await loader.data(for: item(9)) // Successful cache must survive.
        _ = try await loader.data(for: item(8))
        let observed = await transport.snapshot()
        XCTAssertEqual(observed.downloads, [9, 8, 8])
    }
    func testSuspendPreservesCompletedCacheAndClearDiscardsIt() async throws {
        let transport = ThumbnailTransport(); let loader = NativeThumbnailLoader(transport: transport)
        _ = try await loader.data(for: item())
        loader.suspend()
        do { _ = try await loader.data(for: item()); XCTFail("Suspended loader accepted read") }
        catch is CancellationError { }
        loader.resume(); _ = try await loader.data(for: item())
        var observed = await transport.snapshot(); XCTAssertEqual(observed.downloads, [8])
        loader.clear(); loader.resume(); _ = try await loader.data(for: item())
        observed = await transport.snapshot(); XCTAssertEqual(observed.downloads, [8, 8])
    }
    func testSuspendCancelsActiveAndQueuedWorkWithoutRetry() async throws {
        let transport = ThumbnailTransport(); await transport.setBlocked(true)
        let loader = NativeThumbnailLoader(transport: transport)
        let tasks = (8..<12).map { id in Task { try await loader.data(for: self.item(Int32(id))) } }
        try await waitForDownload(transport)
        loader.suspend()
        for task in tasks {
            do { _ = try await task.value; XCTFail("Suspended request completed") }
            catch is CancellationError { }
        }
        await transport.setBlocked(false); loader.resume()
        let bytes = try await loader.data(for: item(20))
        XCTAssertEqual(bytes, Data(repeating: 20, count: 64))
        let observed = await transport.snapshot()
        XCTAssertEqual(observed.maximumActive, 1)
        XCTAssertEqual(observed.downloads.count, 2)
        XCTAssertEqual(observed.downloads.last, 20)
    }
    func testCacheEvictsLeastRecentDataAtFourMiB() async throws {
        let transport = ThumbnailTransport(); let loader = NativeThumbnailLoader(transport: transport)
        for id in 8..<16 { _ = try await loader.data(for: item(Int32(id), bytes: 524_288)) }
        _ = try await loader.data(for: item(8, bytes: 524_288)) // Preserve most recent.
        _ = try await loader.data(for: item(16, bytes: 524_288))
        _ = try await loader.data(for: item(8, bytes: 524_288))
        var observed = await transport.snapshot(); XCTAssertEqual(observed.downloads.count, 9)
        _ = try await loader.data(for: item(9, bytes: 524_288))
        observed = await transport.snapshot(); XCTAssertEqual(observed.downloads.count, 10)
        XCTAssertEqual(observed.downloads.last, 9)
    }
    func testCacheAlsoCapsTinyEntriesAtThirtyTwo() async throws {
        let transport = ThumbnailTransport(); let loader = NativeThumbnailLoader(transport: transport)
        for id in 8..<41 { _ = try await loader.data(for: item(Int32(id))) }
        _ = try await loader.data(for: item(8))
        let observed = await transport.snapshot(); XCTAssertEqual(observed.downloads.count, 34)
    }
    func testQueueIsBoundedWhileOneDownloadIsBlocked() async throws {
        let transport = ThumbnailTransport(); await transport.setBlocked(true)
        let loader = NativeThumbnailLoader(transport: transport)
        var rejected = 0
        let tasks = (8..<34).map { id in Task { () -> Bool in
            do { _ = try await loader.data(for: self.item(Int32(id))); return false }
            catch NativeMediaFailure.queueFull { rejected += 1; return true }
            catch { return false }
        } }
        for _ in 0..<1000 {
            if rejected >= 13 { break }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertEqual(rejected, 13) // One active, twelve waiting, thirteen rejected.
        try await waitForDownload(transport)
        loader.suspend()
        for task in tasks { _ = await task.value }
        let observed = await transport.snapshot()
        XCTAssertEqual(observed.downloads.count, 1); XCTAssertEqual(observed.maximumActive, 1)
    }
}
