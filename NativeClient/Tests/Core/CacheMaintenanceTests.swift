import XCTest
@testable import NativeCore

private actor CacheTransport: TDJSONTransport {
    struct Local {
        var size: Int64
        var deletable = true
        var redownloadable = true
        var downloading = false
        var uploading = false
    }
    struct Calls {
        var methods: [String] = []
        var readCounts: [Int32: Int] = [:]
        var deletes: [Int32] = []
        var cancels: [Int32] = []
        var cancelFlags: [Bool] = []
    }
    var files: [Int32: Local] = [:]
    var calls = Calls()
    var cancelFailures = Set<Int32>()
    var deleteFailures = Set<Int32>()
    var uncertainDeletes = Set<Int32>()
    var keepActive = Set<Int32>()
    var badReplies = Set<Int32>()
    var failReadback = Set<Int32>()
    func set(_ id: Int32, _ local: Local) { files[id] = local }
    func failCancel(_ id: Int32) { cancelFailures.insert(id) }
    func failDelete(_ id: Int32) { deleteFailures.insert(id) }
    func uncertainDelete(_ id: Int32) { uncertainDeletes.insert(id) }
    func stayActive(_ id: Int32) { keepActive.insert(id) }
    func malformed(_ id: Int32) { badReplies.insert(id) }
    func loseReadback(_ id: Int32) { failReadback.insert(id) }
    func snapshot() -> Calls { calls }
    func remaining(_ id: Int32) -> Int64? { files[id]?.size }
    func close() async { }
    func request(_ object: [String: Any]) async throws -> [String: Any] {
        let method = object["@type"] as? String ?? ""
        let id = (object["file_id"] as? NSNumber)?.int32Value ?? 0
        calls.methods.append(method)
        guard var local = files[id] else { throw NativeMediaFailure.unavailable }
        switch method {
        case "getFile":
            calls.readCounts[id, default: 0] += 1
            if failReadback.contains(id) && calls.deletes.contains(id) { throw NativeMediaFailure.unavailable }
            return ["@type": "file", "id": badReplies.contains(id) ? Int64(id) + 1 : Int64(id),
                "local": ["downloaded_size": local.size, "can_be_deleted": local.deletable,
                    "can_be_downloaded": local.redownloadable, "is_downloading_active": local.downloading,
                    "path": "PRIVATE_FIXTURE_PATH"],
                "remote": ["is_uploading_active": local.uploading, "id": "PRIVATE_FIXTURE_ID"]]
        case "cancelDownloadFile":
            calls.cancels.append(id); calls.cancelFlags.append(object["only_if_pending"] as? Bool ?? true)
            if cancelFailures.contains(id) { throw NativeMediaFailure.unavailable }
            if !keepActive.contains(id) { local.downloading = false; files[id] = local }
            return ["@type": "ok"]
        case "deleteFile":
            calls.deletes.append(id)
            if deleteFailures.contains(id) { throw NativeMediaFailure.unavailable }
            local.size = 0; files[id] = local
            if uncertainDeletes.contains(id) { throw NativeMediaFailure.unavailable }
            return ["@type": "ok"]
        default: XCTFail("Out-of-scope TDLib request"); throw NativeMediaFailure.unavailable
        }
    }
}

@MainActor final class CacheMaintenanceTests: XCTestCase {
    private let chat: Int64 = -100123
    private func item(_ file: Int32 = 7, thumbnail: Int32? = 8, chatID: Int64 = -100123,
                      mime: String = "video/mp4") -> NativeVideoItem {
        NativeVideoItem(chatID: chatID, messageID: Int64(file), fileID: file, byteCount: 1_000_000,
            title: "fixture.mp4", mimeType: mime,
            thumbnail: thumbnail.map { .init(fileID: $0, byteCount: 128, width: 320, height: 180) })
    }
    private func prepared() async throws -> (CacheTransport, NativeCacheMaintenance) {
        let transport = CacheTransport()
        await transport.set(7, .init(size: 500)); await transport.set(8, .init(size: 100))
        await transport.set(90, .init(size: 999)) // Unregistered subtitle/other-chat file.
        let maintenance = NativeCacheMaintenance(transport: transport)
        try maintenance.setItems([item()], chatID: chat)
        return (transport, maintenance)
    }
    func testStorageIsKnownCatalogDownloadedEstimateAndDeduplicates() async throws {
        let (transport, maintenance) = try await prepared()
        try maintenance.setItems([item(), item()], chatID: chat)
        let usage = try await maintenance.storage(for: chat)
        XCTAssertEqual(usage.artworkBytes, 100); XCTAssertEqual(usage.videoBytes, 500)
        XCTAssertTrue(usage.isEstimate); XCTAssertTrue(usage.scopeKnownCatalogOnly)
        let calls = await transport.snapshot()
        XCTAssertEqual(calls.readCounts, [7: 1, 8: 1]); XCTAssertEqual(Set(calls.methods), ["getFile"])
    }
    func testArtworkClearPreservesVideosAndUnknownFiles() async throws {
        let (transport, maintenance) = try await prepared()
        let result = try await maintenance.clear(kind: .artwork, chatID: chat)
        XCTAssertEqual(result.beforeBytes, 100); XCTAssertEqual(result.afterBytes, 0)
        XCTAssertEqual(result.clearedCount, 1); XCTAssertEqual(result.failedCount, 0)
        XCTAssertTrue(result.verificationComplete)
        let calls = await transport.snapshot(); XCTAssertEqual(calls.deletes, [8]); XCTAssertEqual(calls.cancelFlags, [false])
        let video = await transport.remaining(7), unrelated = await transport.remaining(90)
        XCTAssertEqual(video, 500); XCTAssertEqual(unrelated, 999)
    }
    func testVideoClearUsesExplicitIDsAndKeepsThumbnailAndSubtitle() async throws {
        let (transport, maintenance) = try await prepared()
        let result = try await maintenance.clear(kind: .videos, chatID: chat)
        XCTAssertEqual(result.beforeBytes, 500); XCTAssertEqual(result.remainingBytes, 0)
        let calls = await transport.snapshot(); XCTAssertEqual(calls.deletes, [7])
        XCTAssertTrue(Set(calls.methods).isSubset(of: ["getFile", "cancelDownloadFile", "deleteFile"]))
        let thumbnail = await transport.remaining(8), subtitle = await transport.remaining(90)
        XCTAssertEqual(thumbnail, 100); XCTAssertEqual(subtitle, 999)
    }
    func testSingleCardClearsOnlyItsVideoAndIndependentThumbnail() async throws {
        let (transport, maintenance) = try await prepared()
        await transport.set(9, .init(size: 300))
        try maintenance.setItems([item(), item(9, thumbnail: nil)], chatID: chat)
        let result = try await maintenance.clearItem(item(), chatID: chat)
        XCTAssertEqual(result.beforeBytes, 600); XCTAssertEqual(result.clearedCount, 2)
        XCTAssertEqual(result.failedCount, 0)
        let calls = await transport.snapshot(); XCTAssertEqual(calls.deletes, [7, 8])
        let other = await transport.remaining(9); XCTAssertEqual(other, 300)
    }
    func testUnconfirmedOtherAndZeroChatsAreRejectedBeforeTransport() async throws {
        let transport = CacheTransport(); let maintenance = NativeCacheMaintenance(transport: transport)
        do { _ = try await maintenance.storage(for: chat); XCTFail("Unconfirmed scope accepted") }
        catch NativeCacheFailure.invalidScope { }
        XCTAssertThrowsError(try maintenance.setItems([item()], chatID: 0))
        XCTAssertThrowsError(try maintenance.setItems([item(chatID: -100999)], chatID: chat))
        try maintenance.setItems([item()], chatID: chat)
        XCTAssertThrowsError(try maintenance.setItems([item(chatID: -100999)], chatID: -100999))
        do { _ = try await maintenance.clear(kind: .videos, chatID: -100999); XCTFail("Other chat cleared") }
        catch NativeCacheFailure.invalidScope { }
        let calls = await transport.snapshot(); XCTAssertTrue(calls.methods.isEmpty)
    }
    func testUnknownCardSubtitleAndVideoAsThumbnailAreRejected() async throws {
        let (transport, maintenance) = try await prepared()
        do { _ = try await maintenance.clearItem(item(90, thumbnail: nil), chatID: chat); XCTFail("Unknown card accepted") }
        catch NativeCacheFailure.invalidScope { }
        XCTAssertThrowsError(try maintenance.setItems([item(90, thumbnail: nil, mime: "text/plain")], chatID: chat))
        XCTAssertThrowsError(try maintenance.setItems([item(thumbnail: 7)], chatID: chat))
        XCTAssertThrowsError(try maintenance.setItems(Array(repeating: item(), count: 101), chatID: chat))
        let calls = await transport.snapshot(); XCTAssertTrue(calls.methods.isEmpty)
    }
    func testDownloadIsCanceledAndReadBackInactiveBeforeDeletion() async throws {
        let (transport, maintenance) = try await prepared()
        await transport.set(7, .init(size: 500, downloading: true))
        let result = try await maintenance.clear(kind: .videos, chatID: chat)
        XCTAssertEqual(result.failedCount, 0)
        let calls = await transport.snapshot()
        XCTAssertEqual(calls.methods, ["getFile", "cancelDownloadFile", "getFile", "deleteFile", "getFile"])
    }
    func testStillActiveAfterThreeChecksIsPendingAndNeverDeleted() async throws {
        let (transport, maintenance) = try await prepared()
        await transport.set(7, .init(size: 500, downloading: true)); await transport.stayActive(7)
        let result = try await maintenance.clear(kind: .videos, chatID: chat)
        XCTAssertEqual(result.failedCount, 1); XCTAssertEqual(result.clearedCount, 0)
        XCTAssertEqual(result.afterBytes, 500)
        let calls = await transport.snapshot()
        XCTAssertEqual(calls.cancels, [7]); XCTAssertEqual(calls.readCounts[7], 4); XCTAssertTrue(calls.deletes.isEmpty)
    }
    func testCancelFailureDoesNotRetryOrDelete() async throws {
        let (transport, maintenance) = try await prepared(); await transport.failCancel(7)
        let result = try await maintenance.clear(kind: .videos, chatID: chat)
        XCTAssertEqual(result.failedCount, 1); XCTAssertFalse(result.verificationComplete)
        let calls = await transport.snapshot(); XCTAssertEqual(calls.cancels, [7]); XCTAssertTrue(calls.deletes.isEmpty)
    }
    func testDeleteFailureIsNotRetriedAndCardMustRemain() async throws {
        let (transport, maintenance) = try await prepared(); await transport.failDelete(7)
        let result = try await maintenance.clear(kind: .videos, chatID: chat)
        XCTAssertEqual(result.failedCount, 1); XCTAssertEqual(result.clearedCount, 0)
        XCTAssertEqual(result.afterBytes, 500)
        let calls = await transport.snapshot(); XCTAssertEqual(calls.deletes, [7])
    }
    func testUncertainDeleteResolvedOnlyByReadbackWithoutResubmission() async throws {
        let (transport, maintenance) = try await prepared(); await transport.uncertainDelete(7)
        let result = try await maintenance.clear(kind: .videos, chatID: chat)
        XCTAssertEqual(result.failedCount, 0); XCTAssertEqual(result.clearedCount, 1)
        XCTAssertTrue(result.verificationComplete)
        let calls = await transport.snapshot(); XCTAssertEqual(calls.deletes, [7])
    }
    func testFailedReadbackCannotReportSuccessOrZeroBytes() async throws {
        let (transport, maintenance) = try await prepared(); await transport.loseReadback(7)
        let result = try await maintenance.clear(kind: .videos, chatID: chat)
        XCTAssertEqual(result.failedCount, 1); XCTAssertEqual(result.clearedCount, 0)
        XCTAssertFalse(result.verificationComplete); XCTAssertEqual(result.afterBytes, 500)
    }
    func testLocalOnlyUndeletableOrUploadingFilesArePreserved() async throws {
        for state in [CacheTransport.Local(size: 500, deletable: false),
                      CacheTransport.Local(size: 500, redownloadable: false),
                      CacheTransport.Local(size: 500, uploading: true)] {
            let (transport, maintenance) = try await prepared(); await transport.set(7, state)
            let result = try await maintenance.clear(kind: .videos, chatID: chat)
            XCTAssertEqual(result.failedCount, 1); XCTAssertEqual(result.afterBytes, 500)
            let calls = await transport.snapshot(); XCTAssertTrue(calls.deletes.isEmpty)
        }
    }
    func testMalformedScopeReadbackStopsBeforeAnyMutation() async throws {
        let (transport, maintenance) = try await prepared(); await transport.malformed(7)
        do { _ = try await maintenance.clear(kind: .videos, chatID: chat); XCTFail("Wrong file accepted") }
        catch NativeCacheFailure.malformedReply { }
        let calls = await transport.snapshot(); XCTAssertTrue(calls.cancels.isEmpty); XCTAssertTrue(calls.deletes.isEmpty)
    }
    func testPartiallyClearedCardReportsRemainingFileAndCannotBeHidden() async throws {
        let (transport, maintenance) = try await prepared(); await transport.failDelete(8)
        let result = try await maintenance.clearItem(item(), chatID: chat)
        XCTAssertEqual(result.beforeBytes, 600); XCTAssertEqual(result.afterBytes, 100)
        XCTAssertEqual(result.clearedCount, 1); XCTAssertEqual(result.failedCount, 1)
        let calls = await transport.snapshot(); XCTAssertEqual(calls.deletes, [7, 8])
    }
    func testCatalogVideoWithFallbackMimeCanBeClearedButDocumentsAreRejected() async throws {
        let (transport, maintenance) = try await prepared()
        let fallback = item(mime: "application/octet-stream")
        try maintenance.setItems([fallback], chatID: chat)
        let result = try await maintenance.clearItem(fallback, chatID: chat)
        XCTAssertEqual(result.failedCount, 0); XCTAssertEqual(result.clearedCount, 2)
        for mime in ["text/plain", "application/pdf", "application/octet-stream; charset=utf-8"] {
            XCTAssertThrowsError(try maintenance.setItems([item(mime: mime)], chatID: chat))
        }
        let calls = await transport.snapshot(); XCTAssertEqual(calls.deletes, [7, 8])
    }
}
