import Foundation
import Combine
import UIKit
import AVFoundation
import Network
import SwiftUI

struct NativeChatChoice: Identifiable { let id: Int64; let title: String }

struct InfuseFailurePrompt: Identifiable, Equatable {
    let id = UUID()
    let title: String
    let message: String
    let fallbackStreamID: String?
    let fallbackTitle: String?
    let fallbackItems: [NativeVideoItem]?
    let resumeSeconds: Int
    let fromReviewRoom: Bool
}

struct BuiltinPlaybackRequest: Identifiable {
    let id = UUID()
    let title: String
    let urls: [URL]
    let resumeSeconds: Int
    let itemID: String?
    let streamID: String?
    let fromReviewRoom: Bool
}

@MainActor final class NativeClientController: ObservableObject {
    static let defaultEdgeBaseURL = NativeAppConfig.defaultEdgeBaseURL
    private static let edgeBaseDefaultsKey = "chatcinema.edgeBaseURL"
    private static let edgeBlockSize = 1_048_576
    private static let relayPrefetchWindowBlocks = 128
    private static let relayMaxInFlightUploads = 3
    private static let relaySession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpMaximumConnectionsPerHost = 6
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 30
        cfg.urlCache = nil
        return URLSession(configuration: cfg)
    }()

    @Published private(set) var session: NativeTelegramSession?
    @Published private(set) var status = "请在本机配置后扫码登录。"
    @Published private(set) var chats: [NativeChatChoice] = []
    @Published private(set) var videos: [NativeVideoItem] = []
    @Published private(set) var busy = false
    @Published private(set) var mediaActive = false
    @Published private(set) var statistics: [String: Double] = [:]
    @Published var audioExperiment = false
    @Published private(set) var lastRefresh: Date?
    @Published private(set) var subtitleChoices: [NativeVideoItem] = []
    @Published private(set) var selectedVideo: NativeVideoItem?
    @Published private(set) var maintenanceActive = false
    @Published private(set) var artworkDownloadsPaused = false
    @Published private(set) var cacheUsage: NativeCacheUsage?
    @Published private(set) var cacheStatus = "仅统计当前目录的本机下载，不包含其他应用。"
    @Published private(set) var hiddenVideoCount = 0
    @Published private(set) var hiddenStorageWarning: String?
    @Published private(set) var artworkEpoch = 0

    // b13 edge, progress, playback & review return state
    @Published private(set) var edgeBaseURLString: String
    @Published private(set) var edgeOnline = false
    @Published private(set) var signingDaysRemaining: Double?
    @Published private(set) var edgeThumbEpoch = 0
    @Published private(set) var playbackHistory: NativePlaybackHistoryStore
    @Published var builtinPlayback: BuiltinPlaybackRequest?
    @Published var infuseErrorPrompt: InfuseFailurePrompt?
    @Published var lastFocusedEntryID: String?
    @Published var returnToReviewItemID: String?
    @Published var pendingReopenReview = false

    private let hiddenVideos = NativeHiddenVideos()
    private var cacheMaintenance: NativeCacheMaintenance?
    private var mediaDrainTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var refreshDirty = false
    private var pendingUpdates: [[String: Any]] = []
    private var foreground = true
    private var thumbnailLoader: NativeThumbnailLoader?
    private var transport: TDLibTransport?
    private var catalog: NativeVideoCatalog?
    private var chatID: Int64?
    private var configuring = false
    private var source: NativeMediaSource?
    private var subtitleSource: NativeMediaSource?
    private var check: NativeLoopbackCheck?
    private var audio: AVAudioPlayer?
    private var interruptionObserver: NSObjectProtocol?
    private var bgTask: UIBackgroundTaskIdentifier = .invalid
    private var tgRelayTask: Task<Void, Never>?
    private var streamToItemID: [String: String] = [:]
    private var activeLaunchItems: [NativeVideoItem] = []
    private var activeLaunchStreamID: String?
    private var activeLaunchItemID: String?
    private var activeLaunchTitle: String?
    private var activeLaunchResume = 0
    private var activeLaunchFromReview = false
    private var wentToBackground = false
    private var sourceGeneration = 0
    private var mediaStopTask: Task<Void, Never>?

    init() {
        let saved = UserDefaults.standard.string(forKey: Self.edgeBaseDefaultsKey) ?? Self.defaultEdgeBaseURL
        if let u = URL(string: saved), InfuseLink.isAllowedMediaURL(u, allowLoopback: false) {
            edgeBaseURLString = saved.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        } else {
            edgeBaseURLString = Self.defaultEdgeBaseURL
        }
        playbackHistory = NativePlaybackHistoryStore(fileURL: NativePlaybackHistoryStore.defaultURL())
        Task { await refreshEdgeStatus() }
    }

    var edgeBaseURL: URL {
        URL(string: edgeBaseURLString) ?? URL(string: Self.defaultEdgeBaseURL)!
    }

    var catalogEntries: [NativeCatalogEntry] {
        NativeSegmentGrouper.group(videos)
    }

    @discardableResult
    func updateEdgeBaseURL(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: trimmed), InfuseLink.isAllowedMediaURL(url, allowLoopback: false) else {
            status = "边缘流地址必须是局域网 HTTP/HTTPS 地址，禁止本机回环。"
            return false
        }
        edgeBaseURLString = trimmed
        UserDefaults.standard.set(trimmed, forKey: Self.edgeBaseDefaultsKey)
        Task { await refreshEdgeStatus() }
        status = "已更新边缘流网关：\(trimmed)"
        return true
    }

    func refreshEdgeStatus() async {
        let url = edgeBaseURL.appendingPathComponent("api/v2/status")
        var req = URLRequest(url: url, timeoutInterval: 4)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                edgeOnline = false
                return
            }
            edgeOnline = true
            if let days = (obj["days_remaining"] as? NSNumber)?.doubleValue, days.isFinite {
                signingDaysRemaining = days
            } else {
                signingDaysRemaining = nil
            }
            if let ep = (obj["thumb_epoch"] as? NSNumber)?.intValue {
                edgeThumbEpoch = ep
            }
        } catch {
            edgeOnline = false
        }
    }

    func refreshEdgeThumbnails() async {
        var req = URLRequest(url: edgeBaseURL.appendingPathComponent("api/v2/thumb/refresh"), timeoutInterval: 8)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("{}".utf8)
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode == 200,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let ep = (obj["thumb_epoch"] as? NSNumber)?.intValue {
                edgeThumbEpoch = ep
                status = "已重刷封面缩略图缓存。"
            }
        } catch {
            status = "封面缓存刷新失败，请检查 :18880。"
        }
    }

    func saveAndConnect(id: String, hash: String) async {
        guard !busy, session == nil else { return }
        do {
            let config = NativeAPIConfiguration(apiID: Int(id) ?? 0, apiHash: hash)
            try NativeAccountStore.save(config)
            await connect()
        } catch { status = "本机配置保存失败，请检查输入。" }
    }

    func connect() async {
        guard transport == nil, !busy else { return }
        busy = true; defer { busy = false }
        Task { await refreshEdgeStatus() }
        do {
            guard try NativeAccountStore.configuration() != nil else { status = "尚未配置官方 API。"; return }
            let t = try TDLibTransport { [weak self] value in
                Task { @MainActor in self?.receiveUpdate(value) }
            }
            transport = t; session = NativeTelegramSession(transport: t)
            thumbnailLoader = NativeThumbnailLoader(transport: t)
            let state = try await t.request(["@type": "getAuthorizationState"])
            authorizationUpdate(["@type": "updateAuthorizationState", "authorization_state": state])
        } catch { status = "原生连接尚未就绪；未自动重试。" }
    }

    private func receiveUpdate(_ update: [String: Any]) {
        if update["@type"] as? String == "updateAuthorizationState" { authorizationUpdate(update); return }
        guard let chatID else { return }
        guard NativeCatalogUpdate.affects(update, chatID: chatID) else { return }
        if pendingUpdates.count < 100 { pendingUpdates.append(update) }
        else { pendingUpdates.removeAll(); refreshDirty = true }
        scheduleRefresh()
    }

    private func scheduleRefresh() {
        guard foreground, !mediaActive, !busy, !maintenanceActive, (refreshDirty || !pendingUpdates.isEmpty) else { return }
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 750_000_000)
            guard !Task.isCancelled, let self, self.foreground, !self.mediaActive,
                  !self.busy, !self.maintenanceActive else { return }
            if self.refreshDirty { await self.refresh() }
            else { self.applyPendingUpdates() }
        }
    }

    private func applyPendingUpdates() {
        guard foreground, !mediaActive, !busy, !maintenanceActive, let catalog, let chatID else { return }
        let updates = pendingUpdates; pendingUpdates.removeAll()
        var changed = false
        for update in updates { if catalog.apply(update, chatID: chatID) { changed = true } }
        if changed {
            presentCatalog(catalog.items, chatID: chatID); lastRefresh = Date(); status = "目录已自动更新。"
            if let selectedVideo, !videos.contains(selectedVideo) { cancelSelection() }
        }
    }

    private func authorizationUpdate(_ update: [String: Any]) {
        guard update["@type"] as? String == "updateAuthorizationState", let session else { return }
        session.authorizationUpdate(update)
        switch session.state {
        case .needsConfiguration:
            if !configuring { Task { await self.configure() } }
        case .mayRequestQR: status = "可以发起手机扫码登录。"
        case .waitingForScan: status = "请用手机 Telegram 的设置→设备→连接桌面设备扫描。"
        case .needsPassword: status = "请在本机输入 Telegram 两步验证密码。"
        case .ready: status = "已获得原生登录；请选择指定聊天。"
        case .stopped:
            thumbnailLoader?.clear()
            cacheMaintenance = nil; cacheUsage = nil; hiddenVideoCount = 0
            catalog?.clear(); videos = []; chats = []; chatID = nil
            refreshTask?.cancel(); refreshDirty = false; pendingUpdates.removeAll(); lastRefresh = nil; subtitleChoices = []; selectedVideo = nil
            Task { await self.stopMedia() }
            status = "会话已停止。"
        default: status = "等待官方授权状态。"
        }
    }

    private func configure() async {
        guard !configuring, let session, session.state == .needsConfiguration else { return }
        configuring = true; defer { configuring = false }
        do {
            guard let config = try NativeAccountStore.configuration() else { return }
            let (db, files) = try NativeAccountStore.directories()
            try await session.configure(apiID: config.apiID, apiHash: config.apiHash,
                                        databaseDirectory: db, filesDirectory: files,
                                        encryptionKeyBase64: NativeAccountStore.databaseKey())
        } catch { status = "本机初始化失败；没有重复登录或发送验证码。" }
    }

    func requestQR() async {
        guard !busy, let session else { return }
        busy = true; defer { busy = false }
        do { try await session.requestQR() } catch { status = "扫码请求未完成；未自动重试。" }
    }

    func password(_ value: String) async {
        guard !busy, let session else { return }
        busy = true; defer { busy = false }
        do { try await session.submitPassword(value) } catch { status = "验证未完成，请检查本机状态。" }
    }

    func findSpecifiedChat() async {
        guard !busy, session?.state == .ready, let transport else { return }
        busy = true; defer { busy = false }
        do {
            let targetName = NativeAppConfig.defaultTargetChat
            var reply = try await transport.request(["@type": "searchChats", "query": targetName, "limit": 20])
            if (reply["chat_ids"] as? [NSNumber] ?? []).isEmpty {
                reply = try await transport.request(["@type": "searchChatsOnServer", "query": targetName, "limit": 20])
            }
            guard reply["@type"] as? String == "chats", let ids = reply["chat_ids"] as? [NSNumber], ids.count <= 20 else {
                throw TelegramClientFailure.malformedReply
            }
            var result: [NativeChatChoice] = []
            for id in ids {
                let chat = try await transport.request(["@type": "getChat", "chat_id": id.int64Value])
                guard chat["@type"] as? String == "chat", let title = chat["title"] as? String,
                      (chat["id"] as? NSNumber)?.int64Value == id.int64Value else { throw TelegramClientFailure.malformedReply }
                if title.caseInsensitiveCompare(targetName) == .orderedSame { result.append(.init(id: id.int64Value, title: title)) }
            }
            chats = result
            status = result.isEmpty ? "未找到名称完全匹配的 \(targetName)；未读取其他聊天历史。" : "请选择并确认下面的聊天身份。"
        } catch { status = "指定聊天查询失败；未扩大读取范围。" }
    }

    func select(_ chat: NativeChatChoice) async {
        guard !busy, let session, let transport else { return }
        do {
            try session.selectChat(chat.id)
            if let old = chatID, old != chat.id { _ = try await transport.request(["@type": "closeChat", "chat_id": old]) }
            _ = try await transport.request(["@type": "openChat", "chat_id": chat.id])
            thumbnailLoader?.clear(); thumbnailLoader?.resume(); artworkEpoch += 1
            chatID = chat.id
            cacheMaintenance = NativeCacheMaintenance(transport: transport)
            cacheUsage = nil; artworkDownloadsPaused = false
            catalog = NativeVideoCatalog(session: session)
            await refresh()
        } catch { status = "聊天确认未完成。" }
    }

    func refreshManually() async {
        guard !busy, !mediaActive, !maintenanceActive else { return }
        resumeArtwork()
        thumbnailLoader?.retryFailed()
        artworkEpoch += 1
        await refreshEdgeStatus()
        await refresh()
    }

    func refresh() async {
        guard !busy, !maintenanceActive, let catalog, let chatID else { return }
        refreshDirty = false
        busy = true; defer { busy = false; scheduleRefresh() }
        do {
            let result = try await catalog.refresh(chatID: chatID)
            guard self.chatID == chatID else { return }
            presentCatalog(result, chatID: chatID); lastRefresh = Date(); status = "目录已更新。"
            applyPendingUpdates()
        } catch { status = "暂时无法更新，已保留原目录。可稍后重试。" }
    }

    func thumbnailData(for item: NativeVideoItem) async -> Data? {
        guard foreground, !busy, !mediaActive, !maintenanceActive, !artworkDownloadsPaused, item.chatID == chatID,
              videos.contains(item), let thumbnailLoader else { return nil }
        do {
            let bytes = try await thumbnailLoader.data(for: item)
            try Task.checkCancellation()
            guard foreground, !mediaActive, !maintenanceActive, !artworkDownloadsPaused,
                  item.chatID == chatID, videos.contains(item) else { return nil }
            return bytes
        } catch { return nil }
    }

    func choose(_ item: NativeVideoItem, fromStart: Bool = false) async {
        guard !busy, !mediaActive, !maintenanceActive, videos.contains(item), let catalog else { return }
        let matches = NativeVideoCatalog.matchingSubtitles(for: item, among: catalog.subtitles)
        let pos = fromStart ? 0 : playbackHistory.resumeSeconds(for: item.id)
        if matches.isEmpty { await open(item, position: pos) }
        else { selectedVideo = item; subtitleChoices = matches }
    }

    func cancelSelection() { selectedVideo = nil; subtitleChoices = [] }

    func playSelection(subtitle: NativeVideoItem?) async {
        guard let item = selectedVideo, subtitle == nil || subtitleChoices.contains(subtitle!) else { return }
        let pos = playbackHistory.resumeSeconds(for: item.id)
        cancelSelection(); await open(item, subtitle: subtitle, position: pos)
    }

    func streamURL(for streamID: String) -> URL {
        var comps = URLComponents(url: edgeBaseURL.appendingPathComponent("api/v2/stream"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "id", value: streamID)]
        return comps.url!
    }

    static func tgStreamID(for item: NativeVideoItem) -> String {
        let safeChat = String(abs(item.chatID))
        return "tg-\(safeChat)-\(item.messageID)-\(item.fileID)"
    }

    // Play a single Telegram item via cinema-edge.local:18880 + Infuse x-callback-url
    func open(_ item: NativeVideoItem, subtitle: NativeVideoItem? = nil, position: Int? = nil) async {
        let pos = position ?? playbackHistory.resumeSeconds(for: item.id)
        await openPlaylist([item], subtitle: subtitle, startPosition: pos)
    }

    // Play one or more Telegram segments seamlessly through cinema-edge.local:18880 with Infuse multi-url playlist
    func openPlaylist(_ items: [NativeVideoItem], subtitle: NativeVideoItem? = nil, startPosition: Int = 0) async {
        guard !busy, !maintenanceActive, session?.state == .ready, !items.isEmpty,
              items.allSatisfy({ $0.chatID == chatID && videos.contains($0) }),
              let transport else { return }
        busy = true; defer { busy = false; scheduleRefresh() }
        await stopMedia()
        thumbnailLoader?.suspend()
        status = "正在预热 cinema-edge.local:18880 边缘缓存…"

        var sessionEntries: [[String: Any]] = []
        var readersByID: [String: NativeRangeReader] = [:]
        var itemsByStreamID: [String: NativeVideoItem] = [:]
        var playlistVideos: [Video] = []
        var subtitleEdgeURL: URL?

        for item in items {
            let sid = Self.tgStreamID(for: item)
            readersByID[sid] = NativeRangeReader(item: item, transport: transport)
            itemsByStreamID[sid] = item
            streamToItemID[sid] = item.id
            let pres = NativeMediaPresentation(title: item.title, durationSeconds: item.durationSeconds,
                                               width: item.width, height: item.height)
            sessionEntries.append([
                "id": sid,
                "size": item.byteCount,
                "name": pres.title,
                "kind": item.mimeType.hasPrefix("video/") ? item.mimeType : "video/mp4"
            ])
            playlistVideos.append(Video(
                id: sid,
                title: pres.title,
                mediaURL: streamURL(for: sid),
                subtitleURL: nil,
                positionSeconds: playlistVideos.isEmpty ? startPosition : 0
            ))
        }

        var subStreamID: String?
        var subPayload: Data?
        if let subtitle, subtitle.chatID == chatID, catalog?.subtitles.contains(subtitle) == true {
            do {
                let subReader = NativeRangeReader(item: subtitle, transport: transport)
                var bytes = Data(); var offset: Int64 = 0
                while offset < subtitle.byteCount {
                    let count = Int(min(Int64(NativeRangeReader.maximumChunk), subtitle.byteCount - offset))
                    bytes.append(try await subReader.read(offset: offset, count: count)); offset += Int64(count)
                }
                let ext = (subtitle.title as NSString).pathExtension.lowercased()
                if NativeCatalogUpdate.validSubtitle(bytes, extension: ext) {
                    let sid = "tg-sub-\(subtitle.messageID)-\(subtitle.fileID)"
                    subStreamID = sid
                    subPayload = bytes
                    sessionEntries.append([
                        "id": sid, "size": Int64(bytes.count), "name": subtitle.title,
                        "kind": "text/plain; charset=utf-8"
                    ])
                    subtitleEdgeURL = streamURL(for: sid)
                }
            } catch {
                // Continue without subtitle rather than blocking playback.
            }
        }

        if let subEdge = subtitleEdgeURL, !playlistVideos.isEmpty {
            let first = playlistVideos[0]
            playlistVideos[0] = Video(id: first.id, title: first.title, mediaURL: first.mediaURL,
                                      subtitleURL: subEdge, positionSeconds: first.positionSeconds)
        }

        do {
            let cached = try await registerTGSession(items: sessionEntries)
            edgeOnline = true
            if let subStreamID, let subPayload {
                try await putTGBlock(streamID: subStreamID, blockIndex: 0, data: subPayload)
            }
            // Pre-push block 0 and tail moov block for immediate 4K Infuse startup.
            let firstItem = items[0]
            let firstSID = Self.tgStreamID(for: firstItem)
            guard let firstReader = readersByID[firstSID] else { throw NativeMediaFailure.unavailable }
            let lastBlock = Int((firstItem.byteCount - 1) / Int64(Self.edgeBlockSize))
            let alreadyCached = Set(cached[firstSID] ?? [])
            for bIdx in Array(Set([0, lastBlock])).sorted() where !alreadyCached.contains(bIdx) {
                let data = try await readEdgeBlock(reader: firstReader, totalSize: firstItem.byteCount, blockIndex: bIdx)
                try await putTGBlock(streamID: firstSID, blockIndex: bIdx, data: data)
            }

            let link = try InfuseLink.makePlaylist(playlistVideos, position: startPosition)
            startBackgroundRelay(streamIDs: items.map(Self.tgStreamID), readers: readersByID, items: itemsByStreamID,
                                 startItem: firstItem, alreadyCached: alreadyCached)
            activeLaunchItems = items
            activeLaunchStreamID = firstSID
            activeLaunchItemID = firstItem.id
            activeLaunchTitle = playlistVideos[0].title
            activeLaunchResume = startPosition
            activeLaunchFromReview = false
            mediaActive = true
            wentToBackground = false

            UIApplication.shared.open(link) { [weak self] accepted in
                Task { @MainActor in
                    guard let self else { return }
                    if !accepted {
                        await self.stopMedia()
                        self.infuseErrorPrompt = InfuseFailurePrompt(
                            title: "未检测到 Infuse",
                            message: "无法打开 Infuse 播放器，可改用内置播放器直接尝试。",
                            fallbackStreamID: firstSID,
                            fallbackTitle: playlistVideos[0].title,
                            fallbackItems: items,
                            resumeSeconds: startPosition,
                            fromReviewRoom: false
                        )
                    }
                }
            }
            status = "已交给 Infuse（经 cinema-edge.local:18880 二层供流）；播完自动返回。"
        } catch {
            await stopMedia()
            let errText = "cinema-edge.local:18880 供流未就绪：\(error.localizedDescription)"
            status = errText
            infuseErrorPrompt = InfuseFailurePrompt(
                title: "供流启动失败",
                message: "边缘网关（\(edgeBaseURLString)）暂未就绪，请检查网络或改用内置播放器。",
                fallbackStreamID: Self.tgStreamID(for: items[0]),
                fallbackTitle: NativeMediaPresentation(title: items[0].title).title,
                fallbackItems: items,
                resumeSeconds: startPosition,
                fromReviewRoom: false
            )
        }
    }

    // Play an existing :18880 item (49 work / QC review / local file) via Infuse with x-callback-url auto-return
    func openEdgeStream(streamID: String, title: String, durationSeconds: Int? = nil, fromReviewRoom: Bool = false) async {
        let pos = playbackHistory.resumeSeconds(for: streamID)
        let url = streamURL(for: streamID)
        let cleanTitle = NativeMediaPresentation(title: title, durationSeconds: durationSeconds).title
        streamToItemID[streamID] = streamID
        activeLaunchItems = []
        activeLaunchStreamID = streamID
        activeLaunchItemID = streamID
        activeLaunchTitle = cleanTitle
        activeLaunchResume = pos
        activeLaunchFromReview = fromReviewRoom
        if fromReviewRoom { returnToReviewItemID = streamID }

        do {
            let video = Video(id: streamID, title: cleanTitle, mediaURL: url, subtitleURL: nil, positionSeconds: pos)
            let link = try InfuseLink.make(video, position: pos)
            mediaActive = true
            wentToBackground = false
            UIApplication.shared.open(link) { [weak self] accepted in
                Task { @MainActor in
                    guard let self else { return }
                    if !accepted {
                        self.mediaActive = false
                        self.infuseErrorPrompt = InfuseFailurePrompt(
                            title: "未检测到 Infuse",
                            message: "无法调起 Infuse，可改用内置 AVPlayer 快审。",
                            fallbackStreamID: streamID,
                            fallbackTitle: cleanTitle,
                            fallbackItems: nil,
                            resumeSeconds: pos,
                            fromReviewRoom: fromReviewRoom
                        )
                    }
                }
            }
            status = "已送 Infuse 细看（播完自动返回\((fromReviewRoom ? "审片页" : " ChatCinema"))）。"
        } catch {
            status = "播放链接无效（已拦截非局域网地址）。"
        }
    }

    func playWithBuiltinAVPlayer(items: [NativeVideoItem], fromStart: Bool = false) async {
        guard !busy, !maintenanceActive, session?.state == .ready, !items.isEmpty,
              let transport else { return }
        busy = true; defer { busy = false }
        await stopMedia()
        var entries: [[String: Any]] = []
        var readers: [String: NativeRangeReader] = [:]
        var mapItems: [String: NativeVideoItem] = [:]
        var urls: [URL] = []
        for item in items {
            let sid = Self.tgStreamID(for: item)
            readers[sid] = NativeRangeReader(item: item, transport: transport)
            mapItems[sid] = item
            streamToItemID[sid] = item.id
            let pres = NativeMediaPresentation(title: item.title, durationSeconds: item.durationSeconds,
                                               width: item.width, height: item.height)
            entries.append(["id": sid, "size": item.byteCount, "name": pres.title, "kind": "video/mp4"])
            urls.append(streamURL(for: sid))
        }
        do {
            let cached = try await registerTGSession(items: entries)
            let first = items[0]
            let firstSID = Self.tgStreamID(for: first)
            let lastBlock = Int((first.byteCount - 1) / Int64(Self.edgeBlockSize))
            let cachedSet = Set(cached[firstSID] ?? [])
            if let r = readers[firstSID] {
                for b in Array(Set([0, lastBlock])).sorted() where !cachedSet.contains(b) {
                    let data = try await readEdgeBlock(reader: r, totalSize: first.byteCount, blockIndex: b)
                    try await putTGBlock(streamID: firstSID, blockIndex: b, data: data)
                }
            }
            startBackgroundRelay(streamIDs: items.map(Self.tgStreamID), readers: readers, items: mapItems,
                                 startItem: first, alreadyCached: cachedSet)
            let resume = fromStart ? 0 : playbackHistory.resumeSeconds(for: first.id)
            builtinPlayback = BuiltinPlaybackRequest(
                title: NativeMediaPresentation(title: first.title).title,
                urls: urls,
                resumeSeconds: resume,
                itemID: first.id,
                streamID: firstSID,
                fromReviewRoom: false
            )
            mediaActive = true
        } catch {
            status = "内置播放器供流启动失败。"
        }
    }

    func playEdgeWithBuiltinAVPlayer(streamID: String, title: String, resumeSeconds: Int = 0, fromReviewRoom: Bool = false) {
        let cleanTitle = NativeMediaPresentation(title: title).title
        builtinPlayback = BuiltinPlaybackRequest(
            title: cleanTitle,
            urls: [streamURL(for: streamID)],
            resumeSeconds: resumeSeconds,
            itemID: streamID,
            streamID: streamID,
            fromReviewRoom: fromReviewRoom
        )
    }

    func recordBuiltinPlaybackExit(itemID: String?, streamID: String?, positionSeconds: Double?, durationSeconds: Double?) {
        if let itemID, let streamID {
            playbackHistory.recordFinish(itemID: itemID, streamID: streamID,
                                         position: positionSeconds, duration: durationSeconds)
        }
        Task { await stopMedia() }
    }

    func fallbackToBuiltinFromError(_ prompt: InfuseFailurePrompt) {
        infuseErrorPrompt = nil
        if let items = prompt.fallbackItems, !items.isEmpty {
            Task { await playWithBuiltinAVPlayer(items: items, fromStart: prompt.resumeSeconds == 0) }
        } else if let sid = prompt.fallbackStreamID {
            playEdgeWithBuiltinAVPlayer(streamID: sid, title: prompt.fallbackTitle ?? sid,
                                        resumeSeconds: prompt.resumeSeconds, fromReviewRoom: prompt.fromReviewRoom)
        }
    }

    func syntheticTest() async {
        guard !busy, !maintenanceActive else { return }
        busy = true; defer { busy = false; scheduleRefresh() }
        await stopMedia()
        thumbnailLoader?.suspend()
        do {
            guard let file = Bundle.main.url(forResource: "synthetic", withExtension: "mp4") else {
                status = "未包含合成样片。"; return
            }
            builtinPlayback = BuiltinPlaybackRequest(
                title: "合成供流自检.mp4",
                urls: [file],
                resumeSeconds: 0,
                itemID: nil,
                streamID: nil,
                fromReviewRoom: false
            )
            status = "已启动本地合成样片内置播放自检。"
        }
    }

    func playbackCallback(_ url: URL) {
        guard let event = InfuseLink.parseCallback(url) else { return }
        let wasReview = activeLaunchFromReview
        let returnID = activeLaunchItemID
        switch event {
        case .finished(let streamID, let pos, let dur):
            let resolvedItemID = streamID.flatMap { streamToItemID[$0] } ?? activeLaunchItemID
            let resolvedStreamID = streamID ?? activeLaunchStreamID ?? ""
            if let resolvedItemID {
                let fallbackDur = activeLaunchItems.first { $0.id == resolvedItemID }?.durationSeconds.map(Double.init)
                playbackHistory.recordFinish(itemID: resolvedItemID, streamID: resolvedStreamID,
                                             position: pos, duration: dur ?? fallbackDur)
                lastFocusedEntryID = resolvedItemID
            }
            Task {
                await self.stopMedia()
                if let pos, pos >= 3 {
                    self.status = "已返回 ChatCinema · 进度已记至 \(NativeMediaPresentation.formatDuration(Int(pos)))。"
                } else {
                    self.status = "播放已结束，已返回 ChatCinema。"
                }
                if wasReview {
                    self.returnToReviewItemID = returnID
                    self.pendingReopenReview = true
                }
            }
        case .failed(let streamID, let message):
            let resolvedSID = streamID ?? activeLaunchStreamID
            let fallbackItems = activeLaunchItems.isEmpty ? nil : activeLaunchItems
            let fallbackTitle = activeLaunchTitle
            let resume = activeLaunchResume
            Task {
                await self.stopMedia()
                self.status = "Infuse 播放异常：\(message)"
                self.infuseErrorPrompt = InfuseFailurePrompt(
                    title: "Infuse 播放未完成",
                    message: message,
                    fallbackStreamID: resolvedSID,
                    fallbackTitle: fallbackTitle,
                    fallbackItems: fallbackItems,
                    resumeSeconds: resume,
                    fromReviewRoom: wasReview
                )
            }
        }
    }

    func phase(_ phase: ScenePhase) {
        foreground = phase == .active
        if foreground {
            Task { await refreshEdgeStatus() }
            if !mediaActive, !maintenanceActive, !artworkDownloadsPaused {
                thumbnailLoader?.resume(); artworkEpoch += 1
            }
        } else {
            thumbnailLoader?.suspend()
        }
        if phase == .active, chatID != nil { refreshDirty = true; scheduleRefresh() }
        if phase == .background { refreshTask?.cancel() }
        if phase == .background, mediaActive { wentToBackground = true }
    }

    func stopMedia() async {
        if let mediaDrainTask { await mediaDrainTask.value; return }
        mediaStopTask?.cancel(); mediaStopTask = nil
        tgRelayTask?.cancel(); tgRelayTask = nil
        sourceGeneration += 1; check?.cancel(); check = nil
        let previous = source; source = nil
        let previousSubtitle = subtitleSource; subtitleSource = nil
        let drain = Task { [weak self] in
            if let previous {
                let values = await previous.statistics()
                await previous.stopAndDrain()
                self?.statistics = values
            }
            if let previousSubtitle { await previousSubtitle.stopAndDrain() }
            guard let self else { return }
            self.mediaActive = false; self.wentToBackground = false
            self.stopAudioKeepalive()
            self.endBgTask()
            if self.foreground, !self.maintenanceActive, !self.artworkDownloadsPaused {
                self.thumbnailLoader?.resume(); self.artworkEpoch += 1
            }
            self.mediaDrainTask = nil
            self.scheduleRefresh()
        }
        mediaDrainTask = drain; await drain.value
    }

    private func registerTGSession(items: [[String: Any]]) async throws -> [String: [Int]] {
        var req = URLRequest(url: edgeBaseURL.appendingPathComponent("api/v2/tg-session"), timeoutInterval: 6)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["items": items])
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NativeMediaFailure.unavailable
        }
        return obj["cached_blocks"] as? [String: [Int]] ?? [:]
    }

    private func readEdgeBlock(reader: NativeRangeReader, totalSize: Int64, blockIndex: Int) async throws -> Data {
        let start = Int64(blockIndex) * Int64(Self.edgeBlockSize)
        let end = min(totalSize, start + Int64(Self.edgeBlockSize))
        guard start < end else { throw NativeMediaFailure.invalidRange }
        var out = Data()
        out.reserveCapacity(Int(end - start))
        var pos = start
        while pos < end {
            let chunk = Int(min(Int64(NativeRangeReader.maximumChunk), end - pos))
            out.append(try await reader.read(offset: pos, count: chunk))
            pos += Int64(chunk)
        }
        return out
    }

    private func putTGBlock(baseURL: URL? = nil, streamID: String, blockIndex: Int, data: Data) async throws {
        let targetBase = baseURL ?? edgeBaseURL
        var comps = URLComponents(url: targetBase.appendingPathComponent("api/v2/tg-block"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "id", value: streamID), URLQueryItem(name: "n", value: String(blockIndex))]
        var req = URLRequest(url: comps.url!, timeoutInterval: 15)
        req.httpMethod = "PUT"
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue(String(data.count), forHTTPHeaderField: "Content-Length")
        req.httpBody = data
        let (_, resp) = try await Self.relaySession.data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            throw NativeMediaFailure.unavailable
        }
    }

    private func startBackgroundRelay(streamIDs: [String], readers: [String: NativeRangeReader],
                                      items: [String: NativeVideoItem], startItem: NativeVideoItem,
                                      alreadyCached: Set<Int>) {
        try? startAudioKeepalive()
        beginBgTask()
        let baseURL = edgeBaseURL
        let csv = streamIDs.joined(separator: ",")
        let firstSID = Self.tgStreamID(for: startItem)
        let totalBlocks = Int((startItem.byteCount + Int64(Self.edgeBlockSize) - 1) / Int64(Self.edgeBlockSize))
        var prefetchCursor = 1
        var pushed: Set<String> = Set(alreadyCached.map { "\(firstSID):\($0)" })
        pushed.insert("\(firstSID):0")
        pushed.insert("\(firstSID):\(max(0, totalBlocks - 1))")

        let uploadGate = ChatCinemaRelayUploadGate(limit: Self.relayMaxInFlightUploads, session: Self.relaySession)
        tgRelayTask = Task { [weak self] in
            defer { Task { await uploadGate.drain() } }
            while !Task.isCancelled {
                guard let self else { return }
                var servedUrgent = false
                do {
                    var comps = URLComponents(url: baseURL.appendingPathComponent("api/v2/tg-want"), resolvingAgainstBaseURL: false)!
                    comps.queryItems = [URLQueryItem(name: "ids", value: csv), URLQueryItem(name: "wait", value: "2")]
                    let req = URLRequest(url: comps.url!, timeoutInterval: 6)
                    let (data, resp) = try await Self.relaySession.data(for: req)
                    if let http = resp as? HTTPURLResponse, http.statusCode == 200,
                       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let want = obj["want"] as? [String: Any],
                       let wid = want["id"] as? String,
                       let wn = (want["n"] as? NSNumber)?.intValue,
                       let reader = readers[wid],
                       let item = items[wid] {
                        let bytes = try await self.readEdgeBlock(reader: reader, totalSize: item.byteCount, blockIndex: wn)
                        let prio = (want["priority"] as? NSNumber)?.intValue ?? 0
                        if prio <= 0 {
                            try await self.putTGBlock(baseURL: baseURL, streamID: wid, blockIndex: wn, data: bytes)
                        } else {
                            await uploadGate.enqueue(baseURL: baseURL, streamID: wid, blockIndex: wn, data: bytes)
                        }
                        pushed.insert("\(wid):\(wn)")
                        if pushed.count > 1024 { pushed.removeAll(keepingCapacity: true) }
                        servedUrgent = true
                    }
                } catch {
                    if Task.isCancelled { return }
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
                if !servedUrgent, prefetchCursor < min(totalBlocks, Self.relayPrefetchWindowBlocks), let reader = readers[firstSID] {
                    let key = "\(firstSID):\(prefetchCursor)"
                    let n = prefetchCursor
                    prefetchCursor += 1
                    if !pushed.contains(key) {
                        if let bytes = try? await self.readEdgeBlock(reader: reader, totalSize: startItem.byteCount, blockIndex: n) {
                            await uploadGate.enqueue(baseURL: baseURL, streamID: firstSID, blockIndex: n, data: bytes)
                            pushed.insert(key)
                        }
                    }
                }
            }
        }
    }

    private func beginBgTask() {
        endBgTask()
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "ChatCinema.EdgeRelay") { [weak self] in
            Task { @MainActor in self?.endBgTask() }
        }
    }

    private func endBgTask() {
        if bgTask != .invalid {
            UIApplication.shared.endBackgroundTask(bgTask)
            bgTask = .invalid
        }
    }

    private func startAudioKeepalive() throws {
        stopAudioKeepalive()
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default, options: .mixWithOthers)
        try session.setActive(true)
        var wav = Data()
        func ascii(_ s: String) { wav.append(Data(s.utf8)) }
        func u16(_ n: UInt16) { var v = n.littleEndian; withUnsafeBytes(of: &v) { wav.append(contentsOf: $0) } }
        func u32(_ n: UInt32) { var v = n.littleEndian; withUnsafeBytes(of: &v) { wav.append(contentsOf: $0) } }
        ascii("RIFF"); u32(32036); ascii("WAVEfmt "); u32(16); u16(1); u16(1); u32(16000); u32(32000); u16(2); u16(16)
        ascii("data"); u32(32000); wav.append(Data(repeating: 0, count: 32000))
        let player = try AVAudioPlayer(data: wav, fileTypeHint: AVFileType.wav.rawValue)
        player.volume = 0; player.numberOfLoops = -1
        guard player.prepareToPlay(), player.play() else { throw NativeMediaFailure.unavailable }
        audio = player
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: session, queue: .main
        ) { [weak self] note in
            let typeRaw = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue
            if typeRaw == AVAudioSession.InterruptionType.ended.rawValue {
                Task { @MainActor in
                    try? AVAudioSession.sharedInstance().setActive(true)
                    self?.audio?.play()
                }
            }
        }
    }

    private func stopAudioKeepalive() {
        if let obs = interruptionObserver {
            NotificationCenter.default.removeObserver(obs)
            interruptionObserver = nil
        }
        audio?.stop(); audio = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    var canManageLocalFiles: Bool {
        session?.state == .ready && chatID != nil && cacheMaintenance != nil && !busy && !mediaActive && !maintenanceActive && mediaDrainTask == nil
    }
    private func presentCatalog(_ items: [NativeVideoItem], chatID: Int64) {
        videos = hiddenVideos.visible(items); hiddenVideoCount = hiddenVideos.count(chatID: chatID)
        hiddenStorageWarning = hiddenVideos.storageIssue == nil ? nil : "本机隐藏记录暂不可读，已保留原记录；部分卡片可能重新显示。"
        do { try cacheMaintenance?.setItems(items, chatID: chatID) }
        catch { cacheStatus = "当前目录的缓存范围未核实，暂不能清理。"; cacheMaintenance = nil }
    }
    func resumeArtwork() {
        guard !busy, !mediaActive, !maintenanceActive else { return }
        artworkDownloadsPaused = false
        if foreground { thumbnailLoader?.resume(); artworkEpoch += 1 }
    }
    func updateCacheUsage() async {
        guard canManageLocalFiles, let chatID, let cacheMaintenance else { return }
        busy = true; defer { busy = false; scheduleRefresh() }
        cacheStatus = "正在统计当前目录的已下载数据…"
        do {
            cacheUsage = try await cacheMaintenance.storage(for: chatID)
            cacheStatus = "当前目录已下载数据（估算）；不含其他应用及历史目录。"
        } catch { cacheStatus = "暂时无法统计，未删除任何文件。" }
    }
    func clearLocalCache(_ kind: NativeCacheKind) async {
        guard canManageLocalFiles, let chatID, let cacheMaintenance, let transport else { return }
        let wasPaused = artworkDownloadsPaused
        maintenanceActive = true; busy = true
        refreshTask?.cancel(); thumbnailLoader?.suspend()
        if kind == .artwork { artworkDownloadsPaused = true; thumbnailLoader?.clear(); artworkEpoch += 1 }
        _ = transport.beginCacheMaintenance()
        defer {
            transport.endCacheMaintenance(); maintenanceActive = false; busy = false
            if kind == .videos { artworkDownloadsPaused = wasPaused }
            if foreground, !artworkDownloadsPaused { thumbnailLoader?.resume(); artworkEpoch += 1 }
            scheduleRefresh()
        }
        await stopMedia()
        cacheStatus = "正在清理本机下载；Telegram原视频会保留。"
        do {
            let result = try await cacheMaintenance.clear(kind: kind, chatID: chatID)
            cacheUsage = try? await cacheMaintenance.storage(for: chatID)
            if result.failedCount == 0 && result.verificationComplete && result.afterBytes == 0 {
                cacheStatus = kind == .artwork ? "当前目录封面缓存已清理。需要时可恢复封面加载。" : "当前目录视频下载已清理，卡片和Telegram原视频保留。"
            } else { cacheStatus = "部分缓存未能确认清除（\(result.failedCount)项），未重复删除。" }
        } catch { cacheStatus = "缓存清理未完成；已保留目录、登录和Telegram原视频。" }
        status = cacheStatus
    }
    func removeLocalVideo(_ item: NativeVideoItem) async -> Bool {
        guard canManageLocalFiles, videos.contains(item), let chatID,
              let cacheMaintenance, let transport else { return false }
        maintenanceActive = true; busy = true; refreshTask?.cancel(); thumbnailLoader?.suspend()
        status = "正在移除本机卡片并清理对应下载…"
        _ = transport.beginCacheMaintenance()
        defer {
            transport.endCacheMaintenance(); maintenanceActive = false; busy = false
            if foreground, !artworkDownloadsPaused { thumbnailLoader?.resume(); artworkEpoch += 1 }
            scheduleRefresh()
        }
        await stopMedia()
        do {
            let result = try await cacheMaintenance.clearItem(item, chatID: chatID)
            guard result.failedCount == 0, result.verificationComplete, result.afterBytes == 0 else {
                status = "对应缓存清理未完成，已保留卡片。"; cacheStatus = status; return false
            }
            thumbnailLoader?.discardCachedImage(for: item)
            do { try hiddenVideos.hide(item) }
            catch { status = "缓存已清理，但隐藏记录保存失败，已保留卡片。"; return false }
            if let catalog { presentCatalog(catalog.items, chatID: chatID) }
            cacheUsage = nil; status = "已移除本机卡片及对应缓存，Telegram原视频保留。"
            return true
        } catch { status = "本机清理未完成，已保留卡片和Telegram原视频。"; return false }
    }
    func restoreHiddenVideos() {
        guard canManageLocalFiles, let chatID, let catalog else { return }
        do {
            try hiddenVideos.restore(chatID: chatID)
            presentCatalog(catalog.items, chatID: chatID)
            status = "本机隐藏卡片已恢复；视频会在播放时按需下载。"
        } catch { status = "隐藏卡片恢复未完成，原记录已保留。" }
    }
}

private actor ChatCinemaRelayUploadGate {
    private let limit: Int
    private let session: URLSession
    private var inFlight = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int, session: URLSession) {
        self.limit = max(1, limit)
        self.session = session
    }

    func enqueue(baseURL: URL, streamID: String, blockIndex: Int, data: Data) async {
        while inFlight >= limit {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                waiters.append(c)
            }
        }
        inFlight += 1
        let sess = self.session
        Task {
            defer { Task { await self.release() } }
            var comps = URLComponents(url: baseURL.appendingPathComponent("api/v2/tg-block"), resolvingAgainstBaseURL: false)!
            comps.queryItems = [URLQueryItem(name: "id", value: streamID), URLQueryItem(name: "n", value: String(blockIndex))]
            var req = URLRequest(url: comps.url!, timeoutInterval: 15)
            req.httpMethod = "PUT"
            req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            req.setValue(String(data.count), forHTTPHeaderField: "Content-Length")
            req.httpBody = data
            _ = try? await sess.data(for: req)
        }
    }

    private func release() {
        inFlight = max(0, inFlight - 1)
        if !waiters.isEmpty {
            waiters.removeFirst().resume()
        }
    }

    func drain() async {
        while inFlight > 0 {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }
}
