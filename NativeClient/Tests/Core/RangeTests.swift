import XCTest
@testable import NativeCore

private final class FileTransport: TDJSONTransport {
    var requests: [[String: Any]] = []
    var prefix: [Int64: Int64] = [:]
    var malformedData = false
    var diskPresent = true
    var actualTransfers = 0
    var failDownload = false
    var active = 0
    var maximumActive = 0
    func close() async { }
    func request(_ object: [String: Any]) async throws -> [String: Any] {
        requests.append(object)
        let offset = (object["offset"] as? Int64) ?? 0
        switch object["@type"] as? String {
        case "getFileDownloadedPrefixSize":
            return ["@type": "fileDownloadedPrefixSize", "size": prefix[offset] ?? 0]
        case "downloadFile":
            if failDownload { throw NSError(domain: "ChatCinema.Telegram", code: 400, userInfo: ["file_reason": 6]) }
            let length = Int64((object["limit"] as? Int) ?? 0)
            if !diskPresent || (prefix[offset] ?? 0) < length { actualTransfers += 1 }
            diskPresent = true
            active += 1; maximumActive = max(maximumActive, active)
            try await Task.sleep(nanoseconds: 10_000_000)
            prefix[offset] = Int64((object["limit"] as? Int) ?? 0)
            active -= 1
            return ["@type": "file", "id": 7]
        case "readFilePart":
            guard diskPresent else { throw NSError(domain: "ChatCinema.Telegram", code: 400, userInfo: ["file_reason": 5]) }
            let count = (object["count"] as? Int) ?? 0
            let bytes = Data((0..<count).map { UInt8((offset + Int64($0)) % 256) })
            return ["@type": "data", "data": malformedData ? "not-base64" : bytes.base64EncodedString()]
        default: throw NativeMediaFailure.unavailable
        }
    }
}
final class RangeTests: XCTestCase {
    private func item() -> NativeVideoItem {
        .init(chatID: -100123, messageID: 1, fileID: 7, byteCount: 10_000_000, title: "fixture.mp4", mimeType: "video/mp4")
    }
    func testOnlyMissingRequestedSegmentIsDownloaded() async throws {
        let t = FileTransport(); let reader = NativeRangeReader(item: item(), transport: t)
        let data = try await reader.read(offset: 5000, count: 128)
        XCTAssertEqual(data.count, 128)
        let downloads = t.requests.filter { $0["@type"] as? String == "downloadFile" }
        XCTAssertEqual(downloads.count, 1)
        XCTAssertEqual(downloads[0]["offset"] as? Int64, 5000)
        XCTAssertEqual(downloads[0]["limit"] as? Int, 128)
        XCTAssertEqual(downloads[0]["synchronous"] as? Bool, true)
        XCTAssertEqual(downloads[0]["priority"] as? Int, 32)
    }
    func testCachedSegmentIsValidatedWithoutTransferringAgain() async throws {
        let t = FileTransport(); t.prefix[100] = 1000
        let reader = NativeRangeReader(item: item(), transport: t)
        _ = try await reader.read(offset: 100, count: 64)
        XCTAssertEqual(t.requests.first?["@type"] as? String, "downloadFile")
        XCTAssertEqual(t.actualTransfers, 0)
    }
    func testStaleCacheMetadataIsRevalidatedBeforeReading() async throws {
        let t = FileTransport(); t.prefix[0] = 1000; t.diskPresent = false
        let reader = NativeRangeReader(item: item(), transport: t)
        let data = try await reader.read(offset: 0, count: 32)
        XCTAssertEqual(data.count, 32); XCTAssertEqual(t.actualTransfers, 1)
        XCTAssertEqual(t.requests.map { $0["@type"] as? String }, ["downloadFile", "getFileDownloadedPrefixSize", "readFilePart"])
        XCTAssertEqual(t.requests[0]["limit"] as? Int, 32)
    }
    func testDownloadFailureHasSafeStageAndDoesNotRetryOrRead() async throws {
        let t = FileTransport(); t.failDownload = true
        let reader = NativeRangeReader(item: item(), transport: t)
        do { _ = try await reader.read(offset: 5000, count: 64); XCTFail("Download error was hidden") }
        catch {
            let e = error as NSError
            XCTAssertEqual(e.code, 400); XCTAssertEqual(e.userInfo["file_stage"] as? Int, 2)
            XCTAssertEqual(e.userInfo["file_reason"] as? Int, 6)
        }
        XCTAssertEqual(t.requests.count, 1)
    }
    func testOnlyKnownFileErrorConstantsGetNumericReasons() {
        XCTAssertEqual(NativeFileDiagnostic.reason("File is not inside the cache"), 4)
        XCTAssertEqual(NativeFileDiagnostic.reason("Failed to read the file"), 5)
        XCTAssertEqual(NativeFileDiagnostic.reason("unknown private/path or token"), 0)
    }
    func testOversizedReadIsRejectedBeforeTransport() async throws {
        let t = FileTransport(); let reader = NativeRangeReader(item: item(), transport: t)
        do { _ = try await reader.read(offset: 0, count: NativeRangeReader.maximumChunk + 1); XCTFail("Unbounded read accepted") }
        catch NativeMediaFailure.invalidRange { }
        XCTAssertTrue(t.requests.isEmpty)
    }
    func testParallelSeeksDoNotCancelEachOthersDownloadWindows() async throws {
        let t = FileTransport(); let reader = NativeRangeReader(item: item(), transport: t)
        async let first = reader.read(offset: 100, count: 64)
        async let second = reader.read(offset: 200, count: 64)
        let values = try await (first, second)
        XCTAssertEqual(values.0.count, 64); XCTAssertEqual(values.1.count, 64)
        XCTAssertEqual(t.maximumActive, 1)
    }
    func testMalformedCachedDataIsRejected() async throws {
        let t = FileTransport(); t.prefix[0] = 1000; t.malformedData = true
        let reader = NativeRangeReader(item: item(), transport: t)
        do { _ = try await reader.read(offset: 0, count: 64); XCTFail("Malformed cache accepted") }
        catch NativeMediaFailure.malformedReply { }
    }
    func testVerifiedSameAndContainedRangesNeedNoMoreTransportCalls() async throws {
        let t = FileTransport(); let reader = NativeRangeReader(item: item(), transport: t)
        let first = try await reader.read(offset: 5000, count: 512)
        let repeated = try await reader.read(offset: 5000, count: 512)
        let contained = try await reader.read(offset: 5117, count: 128)
        XCTAssertEqual(repeated, first)
        XCTAssertEqual(contained, Data((0..<128).map { UInt8((5117 + $0) % 256) }))
        XCTAssertEqual(t.requests.count, 3)
    }
    func testConcurrentDuplicateReadsShareVerifiedBytes() async throws {
        let t = FileTransport(); let reader = NativeRangeReader(item: item(), transport: t)
        async let first = reader.read(offset: 2500, count: 128)
        async let duplicate = reader.read(offset: 2500, count: 128)
        let values = try await (first, duplicate)
        XCTAssertEqual(values.0, values.1)
        XCTAssertEqual(t.requests.filter { $0["@type"] as? String == "downloadFile" }.count, 1)
        XCTAssertEqual(t.requests.count, 3)
    }
    func testLeastRecentlyUsedChunkIsEvictedAndMustBeValidatedAgain() async throws {
        let t = FileTransport(); let reader = NativeRangeReader(item: item(), transport: t)
        let chunk = NativeRangeReader.maximumChunk
        _ = try await reader.read(offset: 0, count: chunk)
        _ = try await reader.read(offset: Int64(chunk), count: chunk)
        _ = try await reader.read(offset: 0, count: 32) // First chunk is now most recent.
        _ = try await reader.read(offset: Int64(chunk * 2), count: chunk)
        _ = try await reader.read(offset: 0, count: 32)
        XCTAssertEqual(t.requests.count, 9)
        _ = try await reader.read(offset: Int64(chunk), count: chunk)
        XCTAssertEqual(t.requests.count, 12)
        XCTAssertEqual(t.requests.suffix(3).first?["@type"] as? String, "downloadFile")
        XCTAssertTrue(t.requests.filter { $0["@type"] as? String == "downloadFile" }.allSatisfy {
            let limit = $0["limit"] as? Int ?? 0
            return limit > 0 && limit <= chunk
        })
    }
    func testPartialOverlapDoesNotPretendUnfetchedBytesAreVerified() async throws {
        let t = FileTransport(); let reader = NativeRangeReader(item: item(), transport: t)
        _ = try await reader.read(offset: 100, count: 64)
        let overlapping = try await reader.read(offset: 150, count: 64)
        XCTAssertEqual(overlapping, Data((0..<64).map { UInt8((150 + $0) % 256) }))
        XCTAssertEqual(t.requests.count, 6)
        XCTAssertEqual(t.requests[3]["@type"] as? String, "downloadFile")
    }
    func testFailedReadNeverSeedsVerifiedCache() async throws {
        let t = FileTransport(); let reader = NativeRangeReader(item: item(), transport: t)
        t.malformedData = true
        do { _ = try await reader.read(offset: 0, count: 64); XCTFail("Malformed data accepted") }
        catch NativeMediaFailure.malformedReply { }
        t.malformedData = false
        let bytes = try await reader.read(offset: 0, count: 64)
        XCTAssertEqual(bytes, Data((0..<64).map { UInt8($0) }))
        XCTAssertEqual(t.requests.count, 6)
    }
    func testVerifiedBytesAreNotSharedBetweenPlaybackReaders() async throws {
        let t = FileTransport()
        let first = NativeRangeReader(item: item(), transport: t)
        let second = NativeRangeReader(item: item(), transport: t)
        _ = try await first.read(offset: 500, count: 64)
        _ = try await second.read(offset: 500, count: 64)
        XCTAssertEqual(t.requests.count, 6)
        XCTAssertEqual(t.requests[3]["@type"] as? String, "downloadFile")
    }
    func testCancelledTaskCannotSucceedFromVerifiedCache() async throws {
        let t = FileTransport(); let reader = NativeRangeReader(item: item(), transport: t)
        _ = try await reader.read(offset: 0, count: 64)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await reader.read(offset: 0, count: 32)
        }
        do { _ = try await cancelled.value; XCTFail("Cancelled cache hit succeeded") }
        catch is CancellationError { }
        XCTAssertEqual(t.requests.count, 3)
        let next = try await reader.read(offset: 100, count: 32)
        XCTAssertEqual(next.count, 32)
        XCTAssertEqual(t.requests.count, 6)
    }
    func testSuffixAndClampedRange() throws {
        XCTAssertEqual(try NativeHTTPRange.parse(size: 100, method: "GET", header: "bytes=-5"), .init(offset: 95, count: 5, partial: true))
        XCTAssertEqual(try NativeHTTPRange.parse(size: 100, method: "GET", header: "bytes=95-999"), .init(offset: 95, count: 5, partial: true))
    }
    func testHeadIgnoresRangeAndOpenEndedGetResolves() throws {
        XCTAssertEqual(try NativeHTTPRange.parse(size: 100, method: "HEAD", header: "bytes=20-30"), .init(offset: 0, count: 100, partial: false))
        XCTAssertEqual(try NativeHTTPRange.parse(size: 100, method: "GET", header: "bytes=90-"), .init(offset: 90, count: 10, partial: true))
    }
    func testOneMiBBlockCompletesInSingleDownloadCall() async throws {
        let t = FileTransport(); let reader = NativeRangeReader(item: item(), transport: t)
        let bytes = try await reader.read(offset: 0, count: 1_048_576)
        XCTAssertEqual(bytes.count, 1_048_576)
        let downloads = t.requests.filter { $0["@type"] as? String == "downloadFile" }
        XCTAssertEqual(downloads.count, 1)
        XCTAssertEqual(downloads[0]["limit"] as? Int, 1_048_576)
        XCTAssertEqual(t.requests.count, 3)
    }
    func testInvalidAndMultiRangeRejected() {
        for value in ["bytes=100-", "bytes=5-1", "bytes=-0", "bytes=1-2,5-6", "bytes=abc-", "bytes=1-9223372036854775808"] {
            XCTAssertThrowsError(try NativeHTTPRange.parse(size: 100, method: "GET", header: value))
        }
    }
}
