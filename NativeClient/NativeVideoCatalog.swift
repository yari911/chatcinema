// Own native integration source. Requires a linked TDLib and on-device authorization.
import Foundation

struct NativeThumbnail: Equatable, Hashable {
    let fileID: Int32
    let byteCount: Int64
    let width: Int
    let height: Int
}

struct NativeVideoItem: Identifiable, Equatable {
    let chatID: Int64
    let messageID: Int64
    let fileID: Int32
    let byteCount: Int64
    let title: String
    let mimeType: String
    var thumbnail: NativeThumbnail? = nil
    var minithumbnail: Data? = nil
    var durationSeconds: Int? = nil
    var width: Int? = nil
    var height: Int? = nil
    var id: String { "\(chatID):\(messageID)" }
}

enum NativeCatalogUpdate {
    static func affects(_ update: [String: Any], chatID: Int64) -> Bool {
        let type = update["@type"] as? String
        if type == "updateNewMessage", let message = update["message"] as? [String: Any] {
            return (message["chat_id"] as? NSNumber)?.int64Value == chatID
        }
        return ["updateMessageContent", "updateDeleteMessages"].contains(type ?? "") &&
            (update["chat_id"] as? NSNumber)?.int64Value == chatID
    }
    static func validSubtitle(_ data: Data, extension ext: String) -> Bool {
        guard !data.isEmpty, data.count <= 2_097_152, let text = String(data: data, encoding: .utf8),
              !text.contains("\0") else { return false }
        if ext == "srt" { return text.contains(" --> ") }
        return ext == "ass" && text.contains("[Script Info]") && text.contains("[Events]") && text.contains("Dialogue:")
    }
}

@MainActor final class NativeVideoCatalog {
    private let session: NativeTelegramSession
    private(set) var items: [NativeVideoItem] = []
    private(set) var subtitles: [NativeVideoItem] = []
    private var generation = 0
    private var refreshing = false

    init(session: NativeTelegramSession) { self.session = session }

    // Session enforces the one locally confirmed chat. No search across other chats,
    // message sending, thumbnail fetch or media download is performed by this method.
    func refresh(chatID: Int64) async throws -> [NativeVideoItem] {
        guard !refreshing else { throw TelegramClientFailure.invalidState }
        refreshing = true
        defer { refreshing = false }
        generation += 1
        let current = generation
        var cursor: Int64 = 0
        var seen = Set<Int64>()
        var seenCursors = Set<Int64>()
        var result: [NativeVideoItem] = []
        var subtitleResult: [NativeVideoItem] = []
        // Inclusive TDLib anchors may repeat; hard limits prevent unbounded paging.
        for _ in 0..<20 {
            try Task.checkCancellation()
            let page = try await session.historyPage(chatID: chatID, fromMessageID: cursor)
            guard current == generation else { throw CancellationError() }
            if page.isEmpty { break }
            var oldest: Int64?
            var added = 0
            for message in page {
                guard let value = message["id"] as? NSNumber else {
                    throw TelegramClientFailure.malformedReply
                }
                let id = value.int64Value
                guard id > 0 else { throw TelegramClientFailure.malformedReply }
                oldest = min(oldest ?? id, id)
                guard seen.count < 1000, seen.insert(id).inserted else { continue }
                added += 1
                if let subtitle = Self.subtitle(message, chatID: chatID), subtitleResult.count < 100 { subtitleResult.append(subtitle) }
                if let video = Self.video(message, chatID: chatID), result.count < 100 {
                    result.append(video)
                }
            }
            if result.count >= 100 || seen.count >= 1000 || added == 0 { break }
            guard let next = oldest, next != cursor,
                  cursor == 0 || next < cursor, seenCursors.insert(next).inserted else { break }
            cursor = next
        }
        try Task.checkCancellation()
        guard current == generation else { throw CancellationError() }
        items = result; subtitles = subtitleResult
        return result
    }

    @discardableResult func apply(_ update: [String: Any], chatID: Int64) -> Bool {
        guard NativeCatalogUpdate.affects(update, chatID: chatID) else { return false }
        let type = update["@type"] as? String
        if type == "updateDeleteMessages" {
            guard update["from_cache"] as? Bool != true, let ids = update["message_ids"] as? [NSNumber] else { return false }
            let removed = Set(ids.map(\.int64Value)); let before = items.count + subtitles.count
            items.removeAll { removed.contains($0.messageID) }; subtitles.removeAll { removed.contains($0.messageID) }
            return before != items.count + subtitles.count
        }
        let message: [String: Any]
        if type == "updateNewMessage", let value = update["message"] as? [String: Any] { message = value }
        else if type == "updateMessageContent", let id = update["message_id"] as? NSNumber,
                let content = update["new_content"] as? [String: Any] {
            message = ["id": id, "chat_id": chatID, "content": content]
        } else { return false }
        guard let id = (message["id"] as? NSNumber)?.int64Value, id > 0 else { return false }
        let oldItems = items; let oldSubtitles = subtitles
        let existing = items.firstIndex { $0.messageID == id }
        items.removeAll { $0.messageID == id }; subtitles.removeAll { $0.messageID == id }
        if let video = Self.video(message, chatID: chatID) {
            // Existing identifiers keep their position, so edits do not move focus.
            items.insert(video, at: min(existing ?? 0, items.count)); items = Array(items.prefix(100))
        }
        if let subtitle = Self.subtitle(message, chatID: chatID) {
            subtitles.insert(subtitle, at: 0); subtitles = Array(subtitles.prefix(100))
        }
        return oldItems != items || oldSubtitles != subtitles
    }

    func clear() { generation += 1; items.removeAll(); subtitles.removeAll() }

    static func subtitle(_ message: [String: Any], chatID: Int64) -> NativeVideoItem? {
        guard (message["chat_id"] as? NSNumber)?.int64Value == chatID,
              let messageID = (message["id"] as? NSNumber)?.int64Value, messageID > 0,
              let content = message["content"] as? [String: Any], content["@type"] as? String == "messageDocument",
              let doc = content["document"] as? [String: Any], let name = doc["file_name"] as? String,
              !name.isEmpty, name.count <= 255, !name.contains("/"), !name.contains("\\"),
              name.rangeOfCharacter(from: .controlCharacters) == nil,
              ["srt", "ass"].contains((name as NSString).pathExtension.lowercased()),
              let file = doc["document"] as? [String: Any],
              let rawID = (file["id"] as? NSNumber)?.int64Value, rawID > 0, rawID <= Int64(Int32.max),
              let size = (file["size"] as? NSNumber)?.int64Value, size > 0, size <= 2_097_152,
              let local = file["local"] as? [String: Any],
              local["can_be_downloaded"] as? Bool == true || local["is_downloading_completed"] as? Bool == true else { return nil }
        return NativeVideoItem(chatID: chatID, messageID: messageID, fileID: Int32(rawID), byteCount: size,
                               title: name, mimeType: "text/plain; charset=utf-8")
    }
    static func matchingSubtitles(for video: NativeVideoItem, among candidates: [NativeVideoItem]) -> [NativeVideoItem] {
        let stem = (video.title as NSString).deletingPathExtension.lowercased()
        return candidates.filter {
            let name = ($0.title as NSString).deletingPathExtension.lowercased()
            return $0.chatID == video.chatID && (name == stem || name.hasPrefix(stem + "."))
        }
    }

    private static func video(_ message: [String: Any], chatID: Int64) -> NativeVideoItem? {
        guard (message["chat_id"] as? NSNumber)?.int64Value == chatID,
              let id = (message["id"] as? NSNumber)?.int64Value,
              let content = message["content"] as? [String: Any] else { return nil }
        let media: [String: Any]
        let fileKey: String
        switch content["@type"] as? String {
        case "messageVideo":
            guard let value = content["video"] as? [String: Any] else { return nil }
            media = value; fileKey = "video"
        case "messageDocument":
            guard let value = content["document"] as? [String: Any],
                  let mime = value["mime_type"] as? String, mime.hasPrefix("video/") else { return nil }
            media = value; fileKey = "document"
        default: return nil
        }
        guard let file = media[fileKey] as? [String: Any],
              let rawID = (file["id"] as? NSNumber)?.int64Value,
              rawID > 0, rawID <= Int64(Int32.max),
              let size = (file["size"] as? NSNumber)?.int64Value, size > 0,
              let local = file["local"] as? [String: Any],
              local["can_be_downloaded"] as? Bool == true || local["is_downloading_completed"] as? Bool == true
        else { return nil }
        let rawTitle = media["file_name"] as? String ?? ""
        let cleanTitle = rawTitle.components(separatedBy: .controlCharacters).joined()
        let title = cleanTitle.isEmpty ? "视频-\(id).mp4" : String(cleanTitle.prefix(255))
        let mime = media["mime_type"] as? String ?? "video/mp4"
        var result = NativeVideoItem(chatID: chatID, messageID: id, fileID: Int32(rawID),
                                     byteCount: size, title: title,
                                     mimeType: mime.hasPrefix("video/") ? mime : "application/octet-stream")
        if let dur = boundedInteger(media["duration"], maximum: 86_400) {
            result.durationSeconds = Int(dur)
        }
        if let w = boundedInteger(media["width"], maximum: 16_384),
           let h = boundedInteger(media["height"], maximum: 16_384) {
            result.width = Int(w)
            result.height = Int(h)
        }
        // TDLib requires hidden/secret previews to remain obscured. Until a reveal
        // flow exists, leave those images absent rather than exposing the cover.
        if content["has_spoiler"] as? Bool != true, content["is_secret"] as? Bool != true {
            let cover = content["@type"] as? String == "messageVideo" ? content["cover"] as? [String: Any] : nil
            result.thumbnail = coverThumbnail(cover) ?? jpegThumbnail(media["thumbnail"] as? [String: Any])
            result.minithumbnail = inlineThumbnail(cover?["minithumbnail"] as? [String: Any]) ??
                inlineThumbnail(media["minithumbnail"] as? [String: Any])
        }
        return result
    }
    // Fixed TDLib 4c6377a schema: messageVideo.cover is photo, photo.sizes
    // contains JPEG photoSize objects, each with a photo:file (not thumbnail:file).
    private static func coverThumbnail(_ cover: [String: Any]?) -> NativeThumbnail? {
        guard let sizes = cover?["sizes"] as? [[String: Any]] else { return nil }
        return sizes.compactMap { descriptor($0, fileKey: "photo") }.sorted {
            let leftArea = $0.width * $0.height, rightArea = $1.width * $1.height
            if leftArea != rightArea { return leftArea > rightArea }
            if $0.byteCount != $1.byteCount { return $0.byteCount < $1.byteCount }
            return $0.fileID < $1.fileID
        }.first
    }

    private static func jpegThumbnail(_ thumbnail: [String: Any]?) -> NativeThumbnail? {
        guard let thumbnail, let format = thumbnail["format"] as? [String: Any],
              format["@type"] as? String == "thumbnailFormatJpeg" else { return nil }
        return descriptor(thumbnail, fileKey: "file")
    }

    private static func descriptor(_ image: [String: Any], fileKey: String) -> NativeThumbnail? {
        guard let width = boundedInteger(image["width"], maximum: 2048),
              let height = boundedInteger(image["height"], maximum: 2048),
              let file = image[fileKey] as? [String: Any],
              let id = boundedInteger(file["id"], maximum: Int64(Int32.max)),
              let bytes = boundedInteger(file["size"], maximum: 524_288),
              let local = file["local"] as? [String: Any],
              local["can_be_downloaded"] as? Bool == true || local["is_downloading_completed"] as? Bool == true else { return nil }
        return NativeThumbnail(fileID: Int32(id), byteCount: bytes, width: Int(width), height: Int(height))
    }

    private static func inlineThumbnail(_ thumbnail: [String: Any]?) -> Data? {
        guard let thumbnail,
              boundedInteger(thumbnail["width"], maximum: 100) != nil,
              boundedInteger(thumbnail["height"], maximum: 100) != nil,
              let encoded = thumbnail["data"] as? String, encoded.utf8.count <= 21_848,
              let bytes = Data(base64Encoded: encoded), bytes.count >= 3, bytes.count <= 16_384,
              bytes.base64EncodedString() == encoded,
              bytes.prefix(3) == Data([0xff, 0xd8, 0xff]) else { return nil }
        return bytes
    }

    private static func boundedInteger(_ value: Any?, maximum: Int64) -> Int64? {
        guard let number = value as? NSNumber,
              number.doubleValue.isFinite, number.doubleValue >= 1, number.doubleValue <= Double(maximum),
              number.doubleValue == Double(number.int64Value) else { return nil }
        return number.int64Value
    }

}
