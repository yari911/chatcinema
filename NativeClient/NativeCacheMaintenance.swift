import Foundation

enum NativeCacheKind: Equatable { case artwork, videos }

struct NativeCacheUsage: Equatable {
    let artworkBytes: Int64
    let videoBytes: Int64
    // TDLib localFile.downloaded_size measures downloaded data, not allocated disk
    // space. These totals cover registered catalog files, never all account data.
    let isEstimate = true
    let scopeKnownCatalogOnly = true
}

struct NativeCacheClearResult: Equatable {
    let beforeBytes: Int64
    let afterBytes: Int64
    let clearedCount: Int
    let failedCount: Int
    let verificationComplete: Bool
    var remainingBytes: Int64 { afterBytes }
    let isEstimate = true
    let scopeKnownCatalogOnly = true
}

enum NativeCacheFailure: Error, Equatable {
    case invalidScope, busy, malformedReply
}

// Pinned TDLib schema: 4c6377aa7386c39217878a9a56d581922ad37ca4.
// getStorageStatistics groups unlisted chats under chat_id=0; optimizeStorage's
// fileTypeDocument includes subtitles. Neither is a safe exact-video selector.
// deleteFile deletes only TDLib's local file cache. Register the already confirmed
// catalog and use explicit file IDs, including video documents, without broad GC.
@MainActor final class NativeCacheMaintenance {
    private struct LocalFile {
        let id: Int32
        let downloaded: Int64
        let deletable: Bool
        let redownloadable: Bool
        let downloading: Bool
        let uploading: Bool
    }
    private let transport: TDJSONTransport
    private var selectedChatID: Int64?
    private var videoIDs: [Int32] = []
    private var artworkIDs: [Int32] = []
    private var registeredItems: [NativeVideoItem] = []
    private var busy = false
    private static let maximumSafeInteger: Int64 = 9_007_199_254_740_991

    init(transport: TDJSONTransport) { self.transport = transport }

    // Call after confirming the chat and refreshing its bounded catalog. A new
    // account/chat requires a new maintenance instance; do not share registries.
    func setItems(_ items: [NativeVideoItem], chatID: Int64) throws {
        guard !busy else { throw NativeCacheFailure.busy }
        guard Self.valid(chatID), selectedChatID == nil || selectedChatID == chatID,
              items.count <= 100,
              items.allSatisfy({ $0.chatID == chatID && $0.fileID > 0 && $0.byteCount > 0 &&
                  $0.byteCount <= Self.maximumSafeInteger &&
                  ($0.mimeType.hasPrefix("video/") || $0.mimeType == "application/octet-stream") }) else {
            throw NativeCacheFailure.invalidScope
        }
        let videos = Set(items.map(\.fileID))
        var artwork = Set<Int32>()
        for item in items {
            if let thumbnail = item.thumbnail {
                guard thumbnail.fileID > 0, thumbnail.byteCount > 0,
                      thumbnail.byteCount <= Int64(NativeRangeReader.maximumChunk),
                      !videos.contains(thumbnail.fileID) else { throw NativeCacheFailure.invalidScope }
                artwork.insert(thumbnail.fileID)
            }
        }
        selectedChatID = chatID
        videoIDs = videos.sorted(); artworkIDs = artwork.sorted()
        registeredItems = items
    }

    func storage(for chatID: Int64) async throws -> NativeCacheUsage {
        try requireScope(chatID)
        guard !busy else { throw NativeCacheFailure.busy }
        busy = true; defer { busy = false }
        let artwork = try await inspect(artworkIDs)
        let videos = try await inspect(videoIDs)
        return NativeCacheUsage(artworkBytes: Self.total(artwork), videoBytes: Self.total(videos))
    }

    func clear(kind: NativeCacheKind, chatID: Int64) async throws -> NativeCacheClearResult {
        try requireScope(chatID)
        guard !busy else { throw NativeCacheFailure.busy }
        busy = true; defer { busy = false }
        let ids = kind == .artwork ? artworkIDs : videoIDs
        return try await clearFiles(ids)
    }

    func clearItem(_ item: NativeVideoItem, chatID: Int64) async throws -> NativeCacheClearResult {
        try requireScope(chatID)
        guard !busy else { throw NativeCacheFailure.busy }
        guard registeredItems.contains(item), item.chatID == chatID else { throw NativeCacheFailure.invalidScope }
        busy = true; defer { busy = false }
        var ids = [item.fileID]
        if let thumbnail = item.thumbnail { ids.append(thumbnail.fileID) }
        return try await clearFiles(Array(Set(ids)).sorted())
    }

    private func clearFiles(_ ids: [Int32]) async throws -> NativeCacheClearResult {
        // The controller must first drain playback and pause new media/thumbnail
        // downloads. Each mutation here is attempted once; only status is polled.
        let before = try await inspect(ids)
        var after = Dictionary(uniqueKeysWithValues: before.map { ($0.id, $0.downloaded) })
        var failed = Set<Int32>()
        var verified = true
        for file in before {
            if Task.isCancelled { failed.insert(file.id); verified = false; continue }
            guard !file.uploading else { failed.insert(file.id); continue }
            do {
                let reply = try await transport.request(["@type": "cancelDownloadFile", "file_id": file.id,
                                                         "only_if_pending": false])
                guard reply["@type"] as? String == "ok" else { throw NativeCacheFailure.malformedReply }
            } catch { failed.insert(file.id); verified = false; continue }

            var inactive: LocalFile?
            do {
                for attempt in 0..<3 {
                    let state = try await inspect([file.id])[0]
                    after[file.id] = state.downloaded
                    if !state.downloading && !state.uploading { inactive = state; break }
                    if attempt < 2 { try await Task.sleep(nanoseconds: 50_000_000) }
                }
            } catch { failed.insert(file.id); verified = false; continue }
            guard let state = inactive else { failed.insert(file.id); continue }
            if state.downloaded == 0 { continue }
            guard state.deletable && state.redownloadable else { failed.insert(file.id); continue }
            do {
                try Task.checkCancellation()
                let reply = try await transport.request(["@type": "deleteFile", "file_id": file.id])
                guard reply["@type"] as? String == "ok" else { throw NativeCacheFailure.malformedReply }
            } catch {
                // An uncertain result is resolved by readback, never a second delete.
                failed.insert(file.id)
            }
            do {
                let result = try await inspect([file.id])[0]
                after[file.id] = result.downloaded
                if result.downloaded == 0 && !result.downloading && !result.uploading { failed.remove(file.id) }
                else { failed.insert(file.id) }
            } catch { failed.insert(file.id); verified = false }
        }
        let cleared = before.filter { $0.downloaded > 0 && after[$0.id] == 0 && !failed.contains($0.id) }.count
        return NativeCacheClearResult(beforeBytes: Self.total(before), afterBytes: after.values.reduce(0, +),
            clearedCount: cleared, failedCount: failed.count, verificationComplete: verified)
    }

    private func requireScope(_ chatID: Int64) throws {
        guard Self.valid(chatID), selectedChatID == chatID else { throw NativeCacheFailure.invalidScope }
    }
    private static func valid(_ chatID: Int64) -> Bool {
        chatID != 0 && chatID >= -maximumSafeInteger && chatID <= maximumSafeInteger
    }
    private static func total(_ files: [LocalFile]) -> Int64 { files.reduce(0) { $0 + $1.downloaded } }
    private func inspect(_ ids: [Int32]) async throws -> [LocalFile] {
        var result: [LocalFile] = []
        for id in ids {
            try Task.checkCancellation()
            let reply = try await transport.request(["@type": "getFile", "file_id": id])
            guard reply["@type"] as? String == "file", (reply["id"] as? NSNumber)?.int64Value == Int64(id),
                  let local = reply["local"] as? [String: Any],
                  let downloaded = (local["downloaded_size"] as? NSNumber)?.int64Value,
                  downloaded >= 0, downloaded <= Self.maximumSafeInteger,
                  let deletable = local["can_be_deleted"] as? Bool,
                  let redownloadable = local["can_be_downloaded"] as? Bool,
                  let downloading = local["is_downloading_active"] as? Bool,
                  let remote = reply["remote"] as? [String: Any],
                  let uploading = remote["is_uploading_active"] as? Bool else { throw NativeCacheFailure.malformedReply }
            // Do not access local paths, remote identifiers, contents or credentials.
            result.append(LocalFile(id: id, downloaded: downloaded, deletable: deletable,
                                    redownloadable: redownloadable, downloading: downloading, uploading: uploading))
        }
        return result
    }
}
