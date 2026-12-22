import Foundation

struct Video: Identifiable, Decodable, Equatable {
    let id: String
    let title: String
    let mediaURL: URL
    let subtitleURL: URL?
    var positionSeconds: Int? = nil
}

enum HandoffError: Error { case invalidURL, emptyPlaylist }

enum InfuseCallbackEvent: Equatable {
    case finished(streamID: String?, positionSeconds: Double?, durationSeconds: Double?)
    case failed(streamID: String?, message: String)
}

struct InfuseLink {
    static let successCallback = "chatcinema://x-callback-url/playbackDidFinish"
    static let errorCallback = "chatcinema://x-callback-url/playbackDidFail"

    private static let rfc3986Unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    static func encodeQueryValue(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: rfc3986Unreserved) ?? ""
    }

    static func isLoopbackHost(_ host: String) -> Bool {
        let lower = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return lower == "localhost" || lower == "127.0.0.1" || lower == "::1" || lower == "0.0.0.0" || lower.hasPrefix("127.")
    }

    static func isAllowedMediaURL(_ url: URL, allowLoopback: Bool = false) -> Bool {
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host?.lowercased(), !host.isEmpty,
              url.user == nil, url.password == nil,
              !["t.me", "telegram.me"].contains(host) else {
            return false
        }
        if !allowLoopback && isLoopbackHost(host) {
            return false
        }
        return true
    }

    static func make(_ video: Video, position: Int? = nil) throws -> URL {
        try makePlaylist([video], position: position ?? video.positionSeconds ?? 0)
    }

    static func makePlaylist(_ videos: [Video], position: Int = 0) throws -> URL {
        guard let first = videos.first else { throw HandoffError.emptyPlaylist }
        for video in videos {
            guard isAllowedMediaURL(video.mediaURL, allowLoopback: false),
                  video.subtitleURL.map({ isAllowedMediaURL($0, allowLoopback: false) }) ?? true else {
                throw HandoffError.invalidURL
            }
        }
        var pairs: [(String, String)] = []
        for video in videos {
            pairs.append(("url", video.mediaURL.absoluteString))
        }
        let cleanFilename = first.title.trimmingCharacters(in: .whitespacesAndNewlines)
        pairs.append(("filename", cleanFilename.isEmpty ? first.title : cleanFilename))
        pairs.append(("position", String(max(0, position))))
        if let subtitle = first.subtitleURL {
            pairs.append(("sub", subtitle.absoluteString))
        }
        pairs.append(("x-success", successCallback))
        pairs.append(("x-error", errorCallback))
        let query = pairs.map { "\(encodeQueryValue($0.0))=\(encodeQueryValue($0.1))" }.joined(separator: "&")
        guard let url = URL(string: "infuse://x-callback-url/play?\(query)") else {
            throw HandoffError.invalidURL
        }
        return url
    }

    static func parseCallback(_ url: URL) -> InfuseCallbackEvent? {
        guard url.scheme?.lowercased() == "chatcinema" else { return nil }
        let host = url.host?.lowercased() ?? ""
        let path = url.path
        if host == "home" && path.isEmpty { return nil }

        let isNewSuccess = (host == "x-callback-url" && path == "/playbackDidFinish")
        let isLegacySuccess = (host == "playback" && path == "/success")
        let isNewError = (host == "x-callback-url" && path == "/playbackDidFail")
        let isLegacyError = (host == "playback" && path == "/error")
        guard isNewSuccess || isLegacySuccess || isNewError || isLegacyError else { return nil }

        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func val(_ names: String...) -> String? {
            for name in names {
                if let hit = items.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame })?.value,
                   !hit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return hit
                }
            }
            return nil
        }

        let streamID = extractStreamID(from: val("url"))
        if isNewSuccess || isLegacySuccess {
            let pos = val("position", "time", "pos").flatMap(parseFiniteNumber).flatMap { $0 >= 0 ? $0 : nil }
            let dur = val("duration", "dur").flatMap(parseFiniteNumber).flatMap { $0 > 0 ? $0 : nil }
            return .finished(streamID: streamID, positionSeconds: pos, durationSeconds: dur)
        }
        let rawMsg = val("errorMessage", "error_message", "message", "errorCode") ?? "Infuse 播放失败或连接中断"
        return .failed(streamID: streamID, message: sanitizeMessage(rawMsg))
    }

    static func extractStreamID(from mediaURLString: String?) -> String? {
        guard let raw = mediaURLString,
              let comps = URLComponents(string: raw),
              let id = comps.queryItems?.first(where: { $0.name == "id" })?.value,
              !id.isEmpty, id.count <= 128 else { return nil }
        return id
    }

    private static func parseFiniteNumber(_ raw: String) -> Double? {
        guard let v = Double(raw.trimmingCharacters(in: .whitespacesAndNewlines)), v.isFinite else { return nil }
        return v
    }

    private static func sanitizeMessage(_ raw: String) -> String {
        var text = raw.components(separatedBy: .controlCharacters).joined(separator: " ")
        if let re = try? NSRegularExpression(pattern: #"https?://\S+"#) {
            text = re.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "[媒体地址]")
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "Infuse 播放失败或连接中断" : String(text.prefix(160))
    }
}
