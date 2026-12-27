import SwiftUI
import UIKit
import SceneKit
import AVKit
import CoreImage.CIFilterBuiltins
import ImageIO

@main struct NativeChatCinemaApp: App {
    @StateObject private var controller = NativeClientController()
    @Environment(\.scenePhase) private var phase
    var body: some Scene {
        WindowGroup {
            NativeHomeView(controller: controller)
                .onOpenURL { url in
                    // Top Shelf opens the existing home scene. It must not be
                    // interpreted as an Infuse completion/error callback.
                    if url.scheme == "chatcinema", url.host == "home",
                       url.path.isEmpty, url.query == nil, url.fragment == nil { return }
                    controller.playbackCallback(url)
                }
                .onChange(of: phase) { controller.phase($0) }
        }
    }
}

// High-contrast tvOS pill button style: white background with BLACK ink when focused,
// preventing white-on-white blind buttons across top bar, workbench, and modals.
struct CinemaPillButtonStyle: ButtonStyle {
    var prominent: Bool = false
    var active: Bool = false
    var destructive: Bool = false
    @Environment(\.isFocused) private var isFocused
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let bg: Color = {
            if isFocused { return Color.white }
            if destructive { return Color.red.opacity(0.28) }
            if active { return Color(red: 0.25, green: 0.56, blue: 0.96).opacity(0.55) }
            if prominent { return Color.white.opacity(0.20) }
            return Color.white.opacity(0.11)
        }()
        let fg: Color = {
            if !isEnabled { return Color.white.opacity(0.35) }
            if isFocused { return Color.black }
            return Color.white
        }()
        return configuration.label
            .font(.system(size: 24, weight: active || prominent || isFocused ? .semibold : .medium))
            .foregroundStyle(fg)
            .padding(.horizontal, 26)
            .padding(.vertical, 14)
            .background(bg, in: Capsule())
            .overlay(
                Capsule().stroke(
                    isFocused ? Color.white : (active ? Color(red: 0.55, green: 0.78, blue: 1.0) : Color.white.opacity(0.18)),
                    lineWidth: isFocused ? 2 : 1
                )
            )
            .scaleEffect(isFocused ? (configuration.isPressed ? 1.01 : 1.05) : 1.0)
            .shadow(color: isFocused ? Color.white.opacity(0.28) : .clear, radius: 14, y: 4)
            .animation(.easeOut(duration: 0.14), value: isFocused)
    }
}

private struct NativeHomeView: View {
    @ObservedObject var controller: NativeClientController
    @State private var apiID = ""
    @State private var apiHash = ""
    @State private var hasConfiguration = false
    @State private var showCinema = false
    @State private var showWorldPulse = false
    @State private var worldPulseInitialPillar: WorldPulsePillar = .globalWarRoom
    @State private var showSettings = false
    @State private var selectedCategory: NativeContentCategory = .all
    @State private var episodePickerGroup: NativeEpisodeGroup?
    @State private var removalCandidate: NativeVideoItem?
    @State private var confirmRemoval = false
    @FocusState private var focusedEntryID: String?
    @Namespace private var homeFocus
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 36), count: 4)

    private var allEntries: [NativeCatalogEntry] {
        controller.catalogEntries
    }

    private var filteredEntries: [NativeCatalogEntry] {
        guard selectedCategory != .all else { return allEntries }
        return allEntries.filter { $0.category == selectedCategory }
    }

    private var continueEntries: [(NativeCatalogEntry, Int, Double?)] {
        controller.playbackHistory.continueEntries(from: allEntries)
    }

    private var highlightedEntry: NativeCatalogEntry? {
        filteredEntries.first { $0.id == focusedEntryID } ?? filteredEntries.first
    }

    private var needsAttention: Bool {
        controller.busy || controller.hiddenStorageWarning != nil || ["失败", "未就绪", "未完成", "无法", "异常"].contains { controller.status.contains($0) }
    }

    var body: some View {
        ZStack {
            Color(red: 0.035, green: 0.045, blue: 0.065).ignoresSafeArea()
            LinearGradient(colors: [Color(red: 0.13, green: 0.17, blue: 0.24).opacity(0.65), .clear],
                           startPoint: .topLeading, endPoint: .center).ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 34) {
                    navigation
                    if controller.lastRefresh != nil {
                        if !continueEntries.isEmpty, controller.selectedVideo == nil {
                            continueRow
                        }
                        collectionHeader
                        if let video = controller.selectedVideo { subtitlePicker(video) }
                        else if !filteredEntries.isEmpty { videoGrid }
                        else {
                            VStack(spacing: 22) {
                                Image(systemName: "film").font(.system(size: 54, weight: .light))
                                Text(selectedCategory == .all ? "第一部影片，从这里开始" : "当前分类暂无影片").font(.title2.bold())
                                Text(selectedCategory == .all ? "将视频发送到 \(NativeAppConfig.defaultTargetChat)，即可经边缘媒体网关交给 Infuse 播放。" : "可切换到「全部」或点击「刷新影片」。").foregroundStyle(.secondary)
                                HStack(spacing: 20) {
                                    if selectedCategory != .all {
                                        Button("查看全部") { selectedCategory = .all }
                                            .buttonStyle(CinemaPillButtonStyle(prominent: true))
                                    }
                                    Button("刷新影片") { Task { await controller.refreshManually() } }
                                        .buttonStyle(CinemaPillButtonStyle())
                                        .disabled(controller.busy)
                                }
                            }.frame(maxWidth: .infinity).padding(.vertical, 90).focusSection()
                        }
                    } else { connectionPanel }
                }.padding(.horizontal, 74).padding(.top, 44).padding(.bottom, 80)
            }
        }
        .overlay(alignment: .bottom) {
            if needsAttention {
                HStack(spacing: 16) {
                    if controller.busy { ProgressView() }
                    else { Image(systemName: "exclamationmark.circle") }
                    Text(controller.busy ? controller.status : (controller.hiddenStorageWarning ?? controller.status)).font(.callout).lineLimit(3)
                }.padding(.horizontal, 26).padding(.vertical, 18)
                 .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
                 .padding(.horizontal, 74).padding(.bottom, 28)
                 .allowsHitTesting(false)
            }
        }
        .preferredColorScheme(.dark)
        .focusScope(homeFocus)
        .onAppear { hasConfiguration = (try? NativeAccountStore.configuration()) != nil }
        .onChange(of: controller.pendingReopenReview) { reopen in
            if reopen {
                controller.pendingReopenReview = false
                showCinema = true
            }
        }
        .onChange(of: controller.lastFocusedEntryID) { target in
            if let target {
                focusedEntryID = target
            }
        }
        .fullScreenCover(isPresented: $showCinema) {
            CinemaWorkbenchView(controller: controller)
        }
        .fullScreenCover(item: $controller.builtinPlayback) { req in
            BuiltinAVPlayerView(request: req) { pos, dur in
                controller.recordBuiltinPlaybackExit(itemID: req.itemID, streamID: req.streamID,
                                                     positionSeconds: pos, durationSeconds: dur)
            }
        }
        .sheet(item: $episodePickerGroup) { group in
            EpisodePickerView(group: group, controller: controller) {
                episodePickerGroup = nil
            }
        }
        .sheet(isPresented: $showSettings) { NativeSettingsView(controller: controller) }
        .fullScreenCover(isPresented: $showWorldPulse) {
            WorldPulseView(edgeBaseURL: controller.edgeBaseURL, initialPillar: worldPulseInitialPillar) {
                showWorldPulse = false
            }
        }
        .alert(item: $controller.infuseErrorPrompt) { prompt in
            Alert(
                title: Text(prompt.title),
                message: Text(prompt.message),
                primaryButton: .default(Text("改用内置播放器尝试")) {
                    controller.fallbackToBuiltinFromError(prompt)
                },
                secondaryButton: .cancel(Text("关闭")) {
                    controller.infuseErrorPrompt = nil
                }
            )
        }
        .confirmationDialog("移除这张本机卡片？", isPresented: $confirmRemoval, titleVisibility: .visible) {
            Button("移除卡片并清除对应缓存", role: .destructive) {
                guard let item = removalCandidate else { return }
                let items = controller.videos
                let index = items.firstIndex { $0.id == item.id } ?? 0
                let nextID = index + 1 < items.count ? items[index + 1].id : (index > 0 ? items[index - 1].id : nil)
                Task {
                    if await controller.removeLocalVideo(item) { focusedEntryID = nextID }
                    removalCandidate = nil
                }
            }
            Button("取消", role: .cancel) { removalCandidate = nil }
        } message: {
            Text("只移除本机卡片和下载，保留Telegram原视频。可在设置中恢复隐藏卡片。")
        }
    }

    private var edgeBadge: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(controller.edgeOnline ? Color.green : Color.orange)
                .frame(width: 10, height: 10)
            Text(controller.edgeOnline ? ":18880" : "离线")
            if let days = controller.signingDaysRemaining {
                Text("·")
                Text(String(format: "签名 %.1fd", max(0, days)))
            }
        }
        .font(.system(size: 18, weight: .medium))
        .foregroundStyle(.white.opacity(0.78))
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.white.opacity(0.08), in: Capsule())
    }

    private var navigation: some View {
        HStack(spacing: 16) {
            Image("BrandCover").resizable().scaledToFill().frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 16)).accessibilityHidden(true)
            Text("ChatCinema").font(.system(size: 29, weight: .semibold, design: .rounded))

            if controller.lastRefresh != nil {
                HStack(spacing: 10) {
                    ForEach([NativeContentCategory.all, .salon, .aiVideo]) { cat in
                        Button(cat.rawValue) { selectedCategory = cat }
                            .buttonStyle(CinemaPillButtonStyle(active: selectedCategory == cat))
                    }
                    Button("客厅审片") { showCinema = true }
                        .buttonStyle(CinemaPillButtonStyle(prominent: true))
                    Button("全球态势") {
                        worldPulseInitialPillar = .globalWarRoom
                        showWorldPulse = true
                    }
                    .buttonStyle(CinemaPillButtonStyle(prominent: true))
                    Button("👻 怪谈地图") {
                        worldPulseInitialPillar = .mysteryAtlas
                        showWorldPulse = true
                    }
                    .buttonStyle(CinemaPillButtonStyle(prominent: true))
                    Button("⏳ 历史同日") {
                        worldPulseInitialPillar = .historyToday
                        showWorldPulse = true
                    }
                    .buttonStyle(CinemaPillButtonStyle(prominent: true))
                }.padding(.leading, 18)
            } else {
                HStack(spacing: 10) {
                    Button("客厅审片") { showCinema = true }
                        .buttonStyle(CinemaPillButtonStyle(prominent: true))
                    Button("全球态势") {
                        worldPulseInitialPillar = .globalWarRoom
                        showWorldPulse = true
                    }
                    .buttonStyle(CinemaPillButtonStyle(prominent: true))
                    Button("👻 怪谈地图") {
                        worldPulseInitialPillar = .mysteryAtlas
                        showWorldPulse = true
                    }
                    .buttonStyle(CinemaPillButtonStyle(prominent: true))
                    Button("⏳ 历史同日") {
                        worldPulseInitialPillar = .historyToday
                        showWorldPulse = true
                    }
                    .buttonStyle(CinemaPillButtonStyle(prominent: true))
                }.padding(.leading, 18)
            }

            Spacer(minLength: 10)

            if controller.lastRefresh != nil {
                Text(NativeAppConfig.defaultTargetChat).font(.system(size: 20, weight: .medium)).foregroundStyle(.secondary)
            }
            edgeBadge
            if controller.lastRefresh != nil {
                Button { Task { await controller.refreshManually() } } label: {
                    Image(systemName: "arrow.clockwise")
                }.buttonStyle(CinemaPillButtonStyle())
                 .accessibilityLabel("刷新影片")
                 .disabled(controller.busy || controller.mediaActive)
            }
            Button { showSettings = true } label: {
                Image(systemName: "gearshape")
            }.buttonStyle(CinemaPillButtonStyle())
             .accessibilityLabel("设置与连接")
        }
        .focusSection()
    }

    private var continueRow: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("继续观看").font(.system(size: 32, weight: .bold))
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 30) {
                    ForEach(continueEntries, id: \.0.id) { entry, pos, frac in
                        VStack(alignment: .leading, spacing: 12) {
                            Button { launchEntry(entry, forceResume: true) } label: {
                                NativeVideoArtwork(video: entry.representative, controller: controller,
                                                   badges: ["续播 \(NativeMediaPresentation.formatDuration(pos))"] + entry.badges.prefix(1),
                                                   progress: frac)
                                    .frame(width: 400)
                            }
                            .buttonStyle(.card)
                            Text(entry.title).font(.system(size: 22, weight: .semibold))
                                .lineLimit(1).frame(width: 400, alignment: .leading)
                        }
                    }
                }.padding(.vertical, 8)
            }
        }.focusSection()
    }

    private var collectionHeader: some View {
        HStack(alignment: .bottom, spacing: 40) {
            VStack(alignment: .leading, spacing: 10) {
                Text(selectedCategory == .all ? "最近添加" : selectedCategory.rawValue)
                    .font(.system(size: 44, weight: .bold))
                HStack(spacing: 12) {
                    Text("\(filteredEntries.count) 项")
                    Text("·")
                    Text("Infuse 默认（cinema-edge.local:18880 秒开 · 播完自动回跳）")
                }.font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if let entry = highlightedEntry {
                VStack(alignment: .trailing, spacing: 8) {
                    Text(entry.title).font(.headline).lineLimit(1)
                    Text(entry.badges.isEmpty ? "视频" : entry.badges.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }.frame(maxWidth: 680, alignment: .trailing)
            }
        }.frame(minHeight: 96, alignment: .bottom).padding(.bottom, 6)
    }

    private var videoGrid: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: 40) {
            ForEach(filteredEntries) { entry in
                let progress = entryProgress(entry)
                VStack(alignment: .leading, spacing: 14) {
                    Button { launchEntry(entry, forceResume: true) } label: {
                        NativeVideoArtwork(video: entry.representative, controller: controller,
                                           badges: entry.badges, progress: progress)
                            .id(NativeArtworkIdentity(messageID: entry.representative.id,
                                                      thumbnail: entry.representative.thumbnail,
                                                      mini: entry.representative.minithumbnail))
                    }
                    .buttonStyle(.card)
                    .focused($focusedEntryID, equals: entry.id)
                    .prefersDefaultFocus(entry.id == filteredEntries.first?.id, in: homeFocus)
                    .disabled(controller.busy || controller.mediaActive)
                    .accessibilityLabel(entry.title)
                    .contextMenu {
                        switch entry {
                        case .collection(let group):
                            Button("连播整期（Infuse）") {
                                let target = controller.playbackHistory.resumeTarget(for: group)
                                Task { await controller.openPlaylist(target.items, startPosition: target.positionSeconds) }
                            }
                            Button("从第 1 段开始连播") {
                                Task { await controller.openPlaylist(group.segments, startPosition: 0) }
                            }
                            Button("选集单播…") { episodePickerGroup = group }
                            Button("用内置 AVPlayer 播放") {
                                Task { await controller.playWithBuiltinAVPlayer(items: group.segments, fromStart: false) }
                            }
                        case .single(let item, _, _, _, _):
                            Button("在 Infuse 中播放") { Task { await controller.choose(item) } }
                            if controller.playbackHistory.resumeSeconds(for: item.id) >= 3 {
                                Button("从头开始播放") { Task { await controller.choose(item, fromStart: true) } }
                            }
                            Button("用内置 AVPlayer 播放") {
                                Task { await controller.playWithBuiltinAVPlayer(items: [item], fromStart: false) }
                            }
                            Button("移除本机卡片并清缓存", role: .destructive) {
                                removalCandidate = item; confirmRemoval = true
                            }.disabled(!controller.canManageLocalFiles)
                        }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text(entry.title).font(.system(size: 24, weight: .semibold))
                            .lineLimit(2).frame(height: 60, alignment: .topLeading)
                        Text(entry.badges.isEmpty ? "视频" : entry.badges.joined(separator: "  ·  "))
                            .font(.system(size: 18)).foregroundStyle(.secondary).lineLimit(1)
                    }.padding(.horizontal, 4)
                     .foregroundStyle(focusedEntryID == entry.id ? Color.white : Color.white.opacity(0.82))
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }.focusSection()
    }

    private func entryProgress(_ entry: NativeCatalogEntry) -> Double? {
        switch entry {
        case .single(let item, _, _, _, let dur):
            return controller.playbackHistory.progressFraction(for: item.id, fallbackDuration: dur)
        case .collection(let group):
            let target = controller.playbackHistory.resumeTarget(for: group)
            guard let first = target.items.first, target.positionSeconds >= 3 else { return nil }
            return controller.playbackHistory.progressFraction(for: first.id, fallbackDuration: first.durationSeconds)
        }
    }

    private func launchEntry(_ entry: NativeCatalogEntry, forceResume: Bool) {
        switch entry {
        case .single(let item, _, _, _, _):
            Task { await controller.choose(item, fromStart: !forceResume) }
        case .collection(let group):
            let target = controller.playbackHistory.resumeTarget(for: group)
            Task { await controller.openPlaylist(target.items, startPosition: forceResume ? target.positionSeconds : 0) }
        }
    }

    private var connectionPanel: some View {
        HStack(alignment: .center, spacing: 80) {
            VStack(alignment: .leading, spacing: 26) {
                Text("你的影片，\n在大屏继续。").font(.system(size: 54, weight: .bold))
                Text("连接 Telegram，经 cinema-edge.local:18880 秒开直供 Infuse，播完自动回跳。")
                    .font(.title3).foregroundStyle(.secondary)
                if let session = controller.session {
                    NativeAuthorizationView(controller: controller, session: session)
                } else if hasConfiguration {
                    Button("连接 Telegram") { Task { await controller.connect() } }
                        .buttonStyle(CinemaPillButtonStyle(prominent: true))
                        .disabled(controller.busy)
                } else {
                    TextField("API ID", text: $apiID)
                    SecureField("API Hash", text: $apiHash)
                    Button("保存并连接") {
                        let id = apiID; let hash = apiHash; apiHash = ""
                        Task { await controller.saveAndConnect(id: id, hash: hash) }
                    }.buttonStyle(CinemaPillButtonStyle(prominent: true))
                     .disabled(controller.busy)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            Image("BrandCover").resizable().scaledToFill().frame(width: 520, height: 480)
                .clipped().clipShape(RoundedRectangle(cornerRadius: 40)).accessibilityHidden(true)
        }.padding(.vertical, 60).focusSection()
    }

    private func subtitlePicker(_ video: NativeVideoItem) -> some View {
        VStack(alignment: .leading, spacing: 24) {
            Text("选择字幕").font(.title.bold())
            Text(NativeMediaPresentation(title: video.title).title).foregroundStyle(.secondary)
            HStack(spacing: 20) {
                Button("直接播放") { Task { await controller.playSelection(subtitle: nil) } }
                    .buttonStyle(CinemaPillButtonStyle(prominent: true))
                    .prefersDefaultFocus(true, in: homeFocus)
                ForEach(controller.subtitleChoices) { subtitle in
                    Button(subtitle.title) { Task { await controller.playSelection(subtitle: subtitle) } }
                        .buttonStyle(CinemaPillButtonStyle())
                }
                Button("返回影片") { controller.cancelSelection(); focusedEntryID = video.id }
                    .buttonStyle(CinemaPillButtonStyle())
            }
        }.padding(42).frame(maxWidth: .infinity, alignment: .leading)
         .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 28))
         .disabled(controller.busy)
         .onExitCommand { controller.cancelSelection(); focusedEntryID = video.id }
         .focusSection()
    }
}

private struct EpisodePickerView: View {
    let group: NativeEpisodeGroup
    @ObservedObject var controller: NativeClientController
    let onClose: () -> Void
    var body: some View {
        ZStack {
            Color(red: 0.04, green: 0.05, blue: 0.07).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 28) {
                HStack {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(group.title).font(.system(size: 38, weight: .bold))
                        Text("共 \(group.segments.count) 段 · \(group.badges.joined(separator: " · "))")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("连播整期") {
                        let target = controller.playbackHistory.resumeTarget(for: group)
                        onClose()
                        Task { await controller.openPlaylist(target.items, startPosition: target.positionSeconds) }
                    }.buttonStyle(CinemaPillButtonStyle(prominent: true))
                    Button("关闭") { onClose() }.buttonStyle(CinemaPillButtonStyle())
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        ForEach(Array(group.segments.enumerated()), id: \.element.id) { idx, seg in
                            let pres = NativeMediaPresentation(title: seg.title, durationSeconds: seg.durationSeconds,
                                                               width: seg.width, height: seg.height)
                            let resume = controller.playbackHistory.resumeSeconds(for: seg.id)
                            HStack(spacing: 24) {
                                Text("第 \(idx + 1) 段").font(.headline).frame(width: 110, alignment: .leading)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(pres.badges.joined(separator: " · ").isEmpty ? seg.title : pres.badges.joined(separator: " · "))
                                        .font(.callout)
                                    if resume >= 3 {
                                        Text("已看至 \(NativeMediaPresentation.formatDuration(resume))")
                                            .font(.caption).foregroundStyle(.cyan)
                                    }
                                }
                                Spacer()
                                Button("Infuse 单播") {
                                    onClose()
                                    Task { await controller.open(seg, position: resume) }
                                }.buttonStyle(CinemaPillButtonStyle(prominent: true))
                                Button("内置播放") {
                                    onClose()
                                    Task { await controller.playWithBuiltinAVPlayer(items: [seg], fromStart: false) }
                                }.buttonStyle(CinemaPillButtonStyle())
                            }.padding(22).background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 20))
                        }
                    }
                }
            }.padding(64)
        }.preferredColorScheme(.dark)
    }
}

private struct NativeArtworkIdentity: Hashable {
    let messageID: String
    let thumbnail: NativeThumbnail?
    let mini: Data?
}

private struct NativeVideoArtwork: View {
    let video: NativeVideoItem
    @ObservedObject var controller: NativeClientController
    var badges: [String] = []
    var progress: Double? = nil
    @State private var poster: UIImage?
    private var requestKey: ArtworkRequest {
        ArtworkRequest(messageID: video.id, thumbnail: video.thumbnail,
                       mini: video.minithumbnail, epoch: controller.artworkEpoch,
                       busy: controller.busy, playing: controller.mediaActive,
                       paused: controller.artworkDownloadsPaused, maintaining: controller.maintenanceActive)
    }
    var body: some View {
        Color(white: 0.10).aspectRatio(16.0 / 9.0, contentMode: .fit)
            .overlay {
                GeometryReader { geometry in
                    if let poster {
                        Image(uiImage: poster).resizable().scaledToFill()
                            .frame(width: geometry.size.width, height: geometry.size.height).clipped()
                    } else {
                        VStack(spacing: 10) {
                            Image(systemName: "film").font(.system(size: 36, weight: .light))
                            Text("暂无视频封面").font(.system(size: 17))
                        }.foregroundStyle(.white.opacity(0.5))
                         .frame(width: geometry.size.width, height: geometry.size.height)
                    }
                }
            }
            .overlay(alignment: .bottomLeading) {
                if !badges.isEmpty {
                    HStack(spacing: 8) {
                        ForEach(Array(badges.prefix(3)), id: \.self) { b in
                            Text(b).font(.system(size: 15, weight: .semibold))
                                .padding(.horizontal, 11).padding(.vertical, 6)
                                .background(.black.opacity(0.70), in: Capsule())
                        }
                    }.padding(14).padding(.bottom, progress != nil ? 8 : 0)
                }
            }
            .overlay(alignment: .bottom) {
                if let progress {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Rectangle().fill(.white.opacity(0.25))
                            Rectangle().fill(Color(red: 0.35, green: 0.72, blue: 1.0))
                                .frame(width: geo.size.width * CGFloat(progress))
                        }
                    }.frame(height: 6)
                }
            }
            .foregroundStyle(.white).clipShape(RoundedRectangle(cornerRadius: 18))
            .task(id: requestKey) {
                if controller.artworkDownloadsPaused { poster = nil; return }
                if poster == nil, let mini = video.minithumbnail { poster = Self.decode(mini) }
                guard !controller.busy, !controller.mediaActive, !controller.maintenanceActive else { return }
                if let data = await controller.thumbnailData(for: video), !Task.isCancelled,
                   let image = Self.decode(data) { poster = image }
            }
            .onDisappear { poster = nil }
    }
    private struct ArtworkRequest: Equatable {
        let messageID: String
        let thumbnail: NativeThumbnail?
        let mini: Data?
        let epoch: Int
        let busy: Bool
        let playing: Bool
        let paused: Bool
        let maintaining: Bool
    }
    private static func decode(_ data: Data) -> UIImage? {
        guard !data.isEmpty, data.count <= 524_288,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight] as? NSNumber,
              width.intValue > 0, height.intValue > 0, width.intValue <= 2048, height.intValue <= 2048 else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceThumbnailMaxPixelSize: 640,
                                     kCGImageSourceCreateThumbnailWithTransform: true]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }
}

private struct BuiltinAVPlayerView: View {
    let request: BuiltinPlaybackRequest
    let onExit: (Double?, Double?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVQueuePlayer?
    @State private var exited = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.ignoresSafeArea()
            if let player {
                VideoPlayer(player: player).ignoresSafeArea()
            } else {
                ProgressView("正在缓冲…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack {
                Text(request.title).font(.headline).padding(.horizontal, 18).padding(.vertical, 10)
                    .background(.black.opacity(0.65), in: Capsule())
                Spacer()
                Button("返回") { closePlayer() }.buttonStyle(CinemaPillButtonStyle())
            }.padding(44)
        }
        .onAppear {
            let items = request.urls.map { AVPlayerItem(url: $0) }
            let qp = AVQueuePlayer(items: items)
            if request.resumeSeconds >= 3 {
                qp.seek(to: CMTime(seconds: Double(request.resumeSeconds), preferredTimescale: 600))
            }
            player = qp
            qp.play()
        }
        .onExitCommand { closePlayer() }
        .onDisappear { finishOnce() }
    }

    private func closePlayer() {
        finishOnce()
        dismiss()
    }

    private func finishOnce() {
        guard !exited else { return }
        exited = true
        let cur = player?.currentTime().seconds
        let dur = player?.currentItem?.duration.seconds
        player?.pause()
        onExit((cur?.isFinite == true && (cur ?? 0) >= 0) ? cur : nil,
               (dur?.isFinite == true && (dur ?? 0) > 0) ? dur : nil)
    }
}

private struct NativeSettingsView: View {
    @ObservedObject var controller: NativeClientController
    @Environment(\.dismiss) private var dismiss
    @State private var edgeInput = ""
    @State private var diagnostics = false
    @State private var pendingClear: NativeCacheKind = .artwork
    @State private var confirmClear = false
    private func sizeText(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                HStack {
                    Text("设置与连接").font(.largeTitle.bold())
                    Spacer()
                    Button("完成") { dismiss() }.buttonStyle(CinemaPillButtonStyle(prominent: true))
                }.focusSection()
                Label("默认播放器 · Infuse（x-callback-url 自动回跳）", systemImage: "play.rectangle")
                Text(controller.status).font(.callout).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 14) {
                    Text("cinema-edge 边缘流网关（禁止 127.0.0.1 回环）").font(.headline)
                    HStack(spacing: 16) {
                        TextField(NativeAppConfig.defaultEdgeBaseURL, text: $edgeInput)
                        Button("保存地址") { _ = controller.updateEdgeBaseURL(edgeInput) }
                            .buttonStyle(CinemaPillButtonStyle(prominent: true))
                        Button("重刷封面缓存") { Task { await controller.refreshEdgeThumbnails() } }
                            .buttonStyle(CinemaPillButtonStyle())
                    }
                    HStack(spacing: 18) {
                        Text(controller.edgeOnline ? "状态：在线" : "状态：不可达")
                            .foregroundStyle(controller.edgeOnline ? .green : .orange)
                        if let days = controller.signingDaysRemaining {
                            Text(String(format: "签名剩余：%.1f 天", max(0, days))).foregroundStyle(.secondary)
                        }
                    }.font(.caption)
                }.padding(26).background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 22)).focusSection()

                if let warning = controller.hiddenStorageWarning {
                    Label(warning, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.orange)
                }
                if let date = controller.lastRefresh {
                    HStack { Text("目录更新"); Text(date, style: .time) }.foregroundStyle(.secondary)
                }
                if controller.mediaActive {
                    Button("结束播放供流") { Task { await controller.stopMedia() } }
                        .buttonStyle(CinemaPillButtonStyle(destructive: true))
                }
                if controller.lastRefresh != nil {
                    VStack(alignment: .leading, spacing: 20) {
                        Text("本机缓存").font(.title2.bold())
                        if let usage = controller.cacheUsage {
                            HStack(spacing: 40) {
                                Label("封面 \(sizeText(usage.artworkBytes))", systemImage: "photo")
                                Label("视频 \(sizeText(usage.videoBytes))", systemImage: "film")
                            }.font(.headline)
                        }
                        HStack(spacing: 20) {
                            Button("查看占用") { Task { await controller.updateCacheUsage() } }
                                .buttonStyle(CinemaPillButtonStyle())
                            Button("清除封面缓存") { pendingClear = .artwork; confirmClear = true }
                                .buttonStyle(CinemaPillButtonStyle())
                            Button("清除视频下载") { pendingClear = .videos; confirmClear = true }
                                .buttonStyle(CinemaPillButtonStyle())
                            if controller.artworkDownloadsPaused {
                                Button("恢复封面加载") { controller.resumeArtwork() }
                                    .buttonStyle(CinemaPillButtonStyle(prominent: true))
                            }
                            if controller.hiddenVideoCount > 0 {
                                Button("恢复隐藏卡片（\(controller.hiddenVideoCount)）") { controller.restoreHiddenVideos() }
                                    .buttonStyle(CinemaPillButtonStyle())
                            }
                        }.disabled(!controller.canManageLocalFiles)
                        Text(controller.cacheStatus).font(.callout).foregroundStyle(.secondary)
                    }.padding(26).frame(maxWidth: .infinity, alignment: .leading)
                     .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 22)).focusSection()
                }
                Button(diagnostics ? "收起诊断" : "高级诊断") { diagnostics.toggle() }
                    .buttonStyle(CinemaPillButtonStyle()).focusSection()
                if diagnostics {
                    Text("仅用于本机合成样片排查，不影响 Infuse 默认边缘流。").foregroundStyle(.secondary)
                    Button("内置合成样片自检") { Task { await controller.syntheticTest() } }
                        .buttonStyle(CinemaPillButtonStyle())
                        .disabled(controller.busy || controller.mediaActive)
                }
            }.padding(70)
        }
        .preferredColorScheme(.dark)
        .onAppear { edgeInput = controller.edgeBaseURLString }
        .confirmationDialog(pendingClear == .artwork ? "清除当前目录封面缓存？" : "清除当前目录视频下载？",
                            isPresented: $confirmClear, titleVisibility: .visible) {
            Button("清除本机下载", role: .destructive) { Task { await controller.clearLocalCache(pendingClear) } }
            Button("取消", role: .cancel) { }
        }
    }
}

private struct NativeAuthorizationView: View {
    @ObservedObject var controller: NativeClientController
    @ObservedObject var session: NativeTelegramSession
    @State private var password = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            switch session.state {
            case .mayRequestQR:
                Button("发起手机扫码登录") { Task { await controller.requestQR() } }
                    .buttonStyle(CinemaPillButtonStyle(prominent: true))
                    .disabled(controller.busy)
            case .waitingForScan:
                if let link = session.qrLink { NativeQRView(link: link) }
                Text("手机 Telegram → 设置 → 设备 → 连接桌面设备。二维码只在本机显示。")
            case .needsPassword:
                SecureField("Telegram 两步验证密码", text: $password)
                Button("验证") {
                    let value = password; password = ""
                    Task { await controller.password(value) }
                }.buttonStyle(CinemaPillButtonStyle(prominent: true))
                 .disabled(controller.busy)
            case .ready:
                Button("查找指定聊天 \(NativeAppConfig.defaultTargetChat)") { Task { await controller.findSpecifiedChat() } }
                    .buttonStyle(CinemaPillButtonStyle(prominent: true))
                    .disabled(controller.busy)
                ForEach(controller.chats) { chat in
                    Button("确认 \(chat.title)（\(chat.id)）") { Task { await controller.select(chat) } }
                        .buttonStyle(CinemaPillButtonStyle())
                        .disabled(controller.busy)
                }
            default:
                Text("等待原生客户端授权状态。")
            }
        }
    }
}

private struct NativeQRView: View {
    let link: URL
    private var image: CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(link.absoluteString.utf8)
        guard let output = filter.outputImage else { return nil }
        return CIContext().createCGImage(output.transformed(by: CGAffineTransform(scaleX: 8, y: 8)), from: output.extent.applying(CGAffineTransform(scaleX: 8, y: 8)))
    }
    var body: some View {
        if let image { Image(decorative: image, scale: 1).interpolation(.none).resizable().frame(width: 420, height: 420).padding(24).background(.white) }
        else { Text("本机二维码生成失败；未上传链接。") }
    }
}

// MARK: - Fullscreen Living Room Review Workbench (bridged to local edge outputs via cinema-edge.local:18880)
private struct CinemaWorkbenchView: View {
    struct TVMark: Decodable { let mark: String; let note: String?; let updated_at: String? }
    struct MediaEntry: Decodable, Identifiable {
        let id: String
        let name: String
        let title: String?
        let type: String
        let size: Int?
        let source: String?
        let width: Int?
        let height: Int?
        let created: String?
        let qc: String?
        let badge: String?
        let thumb_url: String?
        let tv_mark: TVMark?
    }
    struct ReviewReport: Decodable, Identifiable {
        let id: String
        let title: String
        let score: Double?
        let verdict: String?
        let mode: String?
        let size: Int?
        let stream_id: String?
        let thumb_url: String?
        let labels: [String]
        let decision: String?
        let tv_mark: TVMark?
    }
    struct Work49: Decodable, Identifiable {
        let id: String
        let name: String
        let title: String?
        let kind: String
        let category: String?
        let size: Int?
        let size_display: String?
        let width: Int?
        let height: Int?
        let created: String?
        let qc: String?
        let badge: String?
        let thumb_url: String?
        let tv_mark: TVMark?
    }
    struct Diagnostics: Decodable {
        let edge_online: Bool?
        let bridge34_online: Bool?
        let node49_online: Bool?
        let works49_count: Int?
        let reviews_count: Int?
        let thumb_epoch: Int?
    }
    struct ListResult: Decodable {
        let media: [MediaEntry]
        let reviews: [ReviewReport]
        let works49: [Work49]?
        let diagnostics: Diagnostics?
        let offline: Bool?
    }

    enum WorkbenchFilter: String, CaseIterable, Identifiable {
        case pending = "待审队列"
        case works49 = "49 最新视频"
        case all = "全部作品"
        var id: String { rawValue }
    }

    struct DisplayCard: Identifiable, Equatable {
        let id: String
        let streamID: String
        let title: String
        let subtitle: String
        let sourceBadge: String
        let resolutionBadge: String?
        let qcBadge: String?
        let mark: String?
        let isVideo: Bool
        let thumbPath: String?
        let sizeBytes: Int?
    }

    @ObservedObject var controller: NativeClientController
    @Environment(\.dismiss) private var dismiss
    @State private var data: ListResult?
    @State private var filter: WorkbenchFilter = .works49
    @State private var selectedCard: DisplayCard?
    @State private var message = "正在连接家庭边缘审片中心…"
    @State private var isLoading = false
    @State private var didAutoSelectFilter = false
    @State private var markStatus = ""
    @State private var errorDetail: String?
    @State private var thumbEpochLocal = 0
    @FocusState private var focusedCardID: String?
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 34), count: 3)

    private var apiBase: URL { controller.edgeBaseURL.appendingPathComponent("api/v2/") }

    private var pendingCards: [DisplayCard] {
        (data?.reviews ?? []).filter { ($0.size ?? 0) > 0 }.map { r in
            let sid = r.stream_id ?? ("qc-" + r.id)
            let qcText = r.decision ?? (r.verdict.map { "\($0)" + (r.score.map { String(format: " %.0f", $0) } ?? "") })
            return DisplayCard(
                id: sid, streamID: sid,
                title: NativeMediaPresentation(title: r.title).title,
                subtitle: [r.mode, r.labels.joined(separator: " / ")].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "),
                sourceBadge: "Astra 视检",
                resolutionBadge: "720p",
                qcBadge: qcText,
                mark: r.tv_mark?.mark,
                isVideo: true,
                thumbPath: r.thumb_url,
                sizeBytes: r.size
            )
        }
    }

    private var work49Cards: [DisplayCard] {
        (data?.works49 ?? []).filter { $0.kind.hasPrefix("video/") && ($0.size ?? 0) > 0 }.map { w in
            let res: String? = {
                if let wd = w.width, let ht = w.height, wd > 0, ht > 0 { return "\(wd)×\(ht)" }
                return NativeMediaPresentation(title: w.name).resolutionBadge
            }()
            return DisplayCard(
                id: w.id, streamID: w.id,
                title: NativeMediaPresentation(title: w.title ?? w.name, width: w.width, height: w.height).title,
                subtitle: [w.created, w.size_display].compactMap { $0 }.joined(separator: " · "),
                sourceBadge: "49 作品",
                resolutionBadge: res,
                qcBadge: w.qc,
                mark: w.tv_mark?.mark,
                isVideo: true,
                thumbPath: w.thumb_url,
                sizeBytes: w.size
            )
        }
    }

    private var allCards: [DisplayCard] {
        var seen = Set<String>()
        var combined: [DisplayCard] = []
        for c in pendingCards + work49Cards where seen.insert(c.id).inserted {
            combined.append(c)
        }
        for m in (data?.media ?? []) where m.type.hasPrefix("video/") && seen.insert(m.id).inserted {
            let res: String? = {
                if let wd = m.width, let ht = m.height, wd > 0, ht > 0 { return "\(wd)×\(ht)" }
                return NativeMediaPresentation(title: m.name).resolutionBadge
            }()
            combined.append(DisplayCard(
                id: m.id, streamID: m.id,
                title: NativeMediaPresentation(title: m.title ?? m.name, width: m.width, height: m.height).title,
                subtitle: [m.created, m.badge].compactMap { $0 }.joined(separator: " · "),
                sourceBadge: m.source == "49" ? "49 作品" : (m.source == "qc" ? "Astra 视检" : "Mac 缓存"),
                resolutionBadge: res,
                qcBadge: m.qc,
                mark: m.tv_mark?.mark,
                isVideo: true,
                thumbPath: m.thumb_url,
                sizeBytes: m.size
            ))
        }
        return combined
    }

    private var visibleCards: [DisplayCard] {
        switch filter {
        case .pending: return pendingCards
        case .works49: return work49Cards
        case .all: return allCards
        }
    }

    var body: some View {
        ZStack {
            Color(red: 0.03, green: 0.04, blue: 0.06).ignoresSafeArea()
            LinearGradient(colors: [Color(red: 0.11, green: 0.15, blue: 0.24).opacity(0.55), .clear],
                           startPoint: .topLeading, endPoint: .bottomTrailing).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 26) {
                header
                if let card = selectedCard {
                    inspectorPanel(card)
                } else {
                    contentGrid
                }
            }.padding(.horizontal, 68).padding(.top, 42).padding(.bottom, 48)
        }
        .preferredColorScheme(.dark)
        .task { await load() }
        .onChange(of: controller.returnToReviewItemID) { retID in
            if let retID, let hit = allCards.first(where: { $0.id == retID }) {
                selectedCard = hit
                focusedCardID = hit.id
            }
        }
        .fullScreenCover(item: $controller.builtinPlayback) { req in
            BuiltinAVPlayerView(request: req) { pos, dur in
                controller.recordBuiltinPlaybackExit(itemID: req.itemID, streamID: req.streamID,
                                                     positionSeconds: pos, durationSeconds: dur)
            }
        }
        .alert(item: $controller.infuseErrorPrompt) { prompt in
            Alert(
                title: Text(prompt.title),
                message: Text(prompt.message),
                primaryButton: .default(Text("改用内置播放器尝试")) {
                    controller.fallbackToBuiltinFromError(prompt)
                },
                secondaryButton: .cancel(Text("关闭")) {
                    controller.infuseErrorPrompt = nil
                }
            )
        }
        .onExitCommand {
            if selectedCard != nil { selectedCard = nil }
            else { dismiss() }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 16) {
                Text("客厅审片工作台").font(.system(size: 40, weight: .bold))
                Spacer()
                Text(message).font(.system(size: 20)).foregroundStyle(.secondary).lineLimit(1)
                Button("重刷封面") { Task { await refreshThumbs() } }
                    .buttonStyle(CinemaPillButtonStyle())
                    .disabled(isLoading)
                Button("刷新") { Task { await load() } }
                    .buttonStyle(CinemaPillButtonStyle())
                    .disabled(isLoading)
                Button("返回片库") { dismiss() }
                    .buttonStyle(CinemaPillButtonStyle(prominent: true))
            }.focusSection()

            HStack(spacing: 14) {
                Button("待审队列 (\(pendingCards.count))") { selectedCard = nil; filter = .pending }
                    .buttonStyle(CinemaPillButtonStyle(active: filter == .pending))
                Button("49 最新视频 (\(work49Cards.count))") { selectedCard = nil; filter = .works49 }
                    .buttonStyle(CinemaPillButtonStyle(active: filter == .works49))
                Button("全部作品 (\(allCards.count))") { selectedCard = nil; filter = .all }
                    .buttonStyle(CinemaPillButtonStyle(active: filter == .all))
                Spacer()
                if let diag = data?.diagnostics {
                    Text(":18880 \(diag.edge_online == true ? "在线" : "离线") · 34 桥接 \(diag.bridge34_online == true ? "正常" : "异常") · 49 \(diag.node49_online == true ? "在线" : "不可达")")
                        .font(.system(size: 18))
                        .foregroundStyle(diag.node49_online == true ? Color.green.opacity(0.9) : Color.orange)
                        .padding(.horizontal, 18).padding(.vertical, 10)
                        .background(.white.opacity(0.08), in: Capsule())
                }
            }.focusSection()
        }
    }

    private var contentGrid: some View {
        Group {
            if isLoading && data == nil {
                VStack(spacing: 20) {
                    ProgressView()
                    Text("正在拉取 34 / 49 真实作品列表…").foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if visibleCards.isEmpty {
                VStack(alignment: .leading, spacing: 20) {
                    Label(data == nil ? "边缘审片接口不可达" : "当前筛选暂无作品",
                          systemImage: data == nil ? "wifi.slash" : "tray")
                        .font(.title2.bold())
                    Text("接口：\(apiBase.appendingPathComponent("fleet-review").absoluteString)")
                        .font(.callout).foregroundStyle(.secondary)
                    if let errorDetail {
                        Text("诊断：\(errorDetail)").font(.callout).foregroundStyle(.orange)
                    } else if let diag = data?.diagnostics {
                        Text("34 桥接：\(diag.bridge34_online == true ? "正常" : "离线") · 49 节点：\(diag.node49_online == true ? "在线" : "不可达") · 49 视频数：\(work49Cards.count) · 待审数：\(pendingCards.count)")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 18) {
                        if filter != .works49 && !work49Cards.isEmpty {
                            Button("查看 49 最新视频") { filter = .works49 }
                                .buttonStyle(CinemaPillButtonStyle(prominent: true))
                        }
                        if filter != .all && !allCards.isEmpty {
                            Button("查看全部作品") { filter = .all }
                                .buttonStyle(CinemaPillButtonStyle(prominent: true))
                        }
                        Button("重试读取") { Task { await load() } }
                            .buttonStyle(CinemaPillButtonStyle())
                    }
                }
                .padding(48)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 28))
                .focusSection()
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 36) {
                        ForEach(visibleCards) { card in
                            VStack(alignment: .leading, spacing: 12) {
                                Button {
                                    markStatus = ""
                                    selectedCard = card
                                } label: {
                                    WorkbenchThumbnail(
                                        edgeBaseURL: controller.edgeBaseURL,
                                        thumbPath: card.thumbPath,
                                        epoch: thumbEpochLocal,
                                        sourceBadge: card.sourceBadge,
                                        resolutionBadge: card.resolutionBadge,
                                        qcBadge: card.qcBadge,
                                        mark: card.mark
                                    )
                                }
                                .buttonStyle(.card)
                                .focused($focusedCardID, equals: card.id)
                                Text(card.title).font(.system(size: 24, weight: .semibold)).lineLimit(2)
                                Text(card.subtitle.isEmpty ? card.sourceBadge : card.subtitle)
                                    .font(.system(size: 18)).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }.padding(.vertical, 8)
                }.focusSection()
            }
        }
    }

    private func inspectorPanel(_ card: DisplayCard) -> some View {
        HStack(alignment: .top, spacing: 48) {
            WorkbenchThumbnail(
                edgeBaseURL: controller.edgeBaseURL,
                thumbPath: card.thumbPath,
                epoch: thumbEpochLocal,
                sourceBadge: card.sourceBadge,
                resolutionBadge: card.resolutionBadge,
                qcBadge: card.qcBadge,
                mark: card.mark
            )
            .frame(width: 760)
            .clipShape(RoundedRectangle(cornerRadius: 24))

            VStack(alignment: .leading, spacing: 22) {
                Text(card.title).font(.system(size: 36, weight: .bold)).lineLimit(3)
                Text(card.subtitle.isEmpty ? card.sourceBadge : card.subtitle)
                    .font(.callout).foregroundStyle(.secondary)
                HStack(spacing: 12) {
                    if let res = card.resolutionBadge { badgePill(res, color: .blue) }
                    if let qc = card.qcBadge { badgePill(qc, color: .purple) }
                    if let m = card.mark {
                        badgePill(m == "PASS" ? "已标通过" : "待重修", color: m == "PASS" ? .green : .orange)
                    } else {
                        badgePill("未标记", color: .gray)
                    }
                }
                if !markStatus.isEmpty {
                    Text(markStatus).font(.callout).foregroundStyle(.green)
                }

                VStack(alignment: .leading, spacing: 14) {
                    Button {
                        controller.playEdgeWithBuiltinAVPlayer(streamID: card.streamID, title: card.title, fromReviewRoom: true)
                    } label: {
                        Label("内置 AVPlayer 秒开快审", systemImage: "play.fill")
                    }.buttonStyle(CinemaPillButtonStyle(prominent: true))

                    Button {
                        Task { await controller.openEdgeStream(streamID: card.streamID, title: card.title, fromReviewRoom: true) }
                    } label: {
                        Label("送 Infuse 细看画质（播完自动回跳）", systemImage: "tv.and.mediabox")
                    }.buttonStyle(CinemaPillButtonStyle())
                }.padding(.top, 8)

                HStack(spacing: 16) {
                    Button("标记通过") { Task { await saveMark(card: card, mark: "PASS") } }
                        .buttonStyle(CinemaPillButtonStyle(active: card.mark == "PASS"))
                    Button("标记待重修") { Task { await saveMark(card: card, mark: "REVISION") } }
                        .buttonStyle(CinemaPillButtonStyle(active: card.mark == "REVISION"))
                    if card.mark != nil {
                        Button("清除标记") { Task { await saveMark(card: card, mark: "CLEAR") } }
                            .buttonStyle(CinemaPillButtonStyle())
                    }
                }.padding(.top, 6)

                Button("← 返回列表") { selectedCard = nil }
                    .buttonStyle(CinemaPillButtonStyle())
                    .padding(.top, 12)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.padding(36).background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 28)).focusSection()
    }

    private func badgePill(_ text: String, color: Color) -> some View {
        Text(text).font(.system(size: 18, weight: .semibold))
            .padding(.horizontal, 14).padding(.vertical, 6)
            .background(color.opacity(0.32), in: Capsule())
    }

    @MainActor private func load() async {
        isLoading = true; defer { isLoading = false }
        let url = apiBase.appendingPathComponent("fleet-review")
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (bytes, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                errorDetail = "HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0)"
                data = nil
                message = "审片接口返回异常"
                return
            }
            let decoded = try JSONDecoder().decode(ListResult.self, from: bytes)
            data = decoded
            errorDetail = nil
            thumbEpochLocal = decoded.diagnostics?.thumb_epoch ?? controller.edgeThumbEpoch
            if !didAutoSelectFilter {
                didAutoSelectFilter = true
                if pendingCards.isEmpty && !work49Cards.isEmpty { filter = .works49 }
                else if pendingCards.isEmpty && !allCards.isEmpty { filter = .all }
            }
            if let retID = controller.returnToReviewItemID,
               let hit = allCards.first(where: { $0.id == retID }) {
                selectedCard = hit
                controller.returnToReviewItemID = nil
            }
            let n49 = work49Cards.count
            message = decoded.offline == true ? "34 暂不可达 · 显示本地片单" : "待审 \(pendingCards.count) · 49 最新视频 \(n49)"
        } catch {
            data = nil
            errorDetail = error.localizedDescription
            message = "家庭边缘媒体中心暂不可达"
        }
    }

    @MainActor private func refreshThumbs() async {
        await controller.refreshEdgeThumbnails()
        thumbEpochLocal = controller.edgeThumbEpoch
        await load()
    }

    @MainActor private func saveMark(card: DisplayCard, mark: String) async {
        var req = URLRequest(url: apiBase.appendingPathComponent("tv-mark"), timeoutInterval: 6)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["id": card.id, "mark": mark])
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                markStatus = "标记保存失败"; return
            }
            markStatus = mark == "PASS" ? "已标记为通过" : (mark == "REVISION" ? "已标记为待重修" : "已清除标记")
            await load()
            if let updated = allCards.first(where: { $0.id == card.id }) {
                selectedCard = updated
            }
        } catch {
            markStatus = "标记保存失败：网络异常"
        }
    }
}

private struct WorkbenchThumbnail: View {
    let edgeBaseURL: URL
    let thumbPath: String?
    let epoch: Int
    let sourceBadge: String
    let resolutionBadge: String?
    let qcBadge: String?
    let mark: String?
    @State private var image: UIImage?

    private var thumbURL: URL? {
        guard let thumbPath, !thumbPath.isEmpty else { return nil }
        let base = edgeBaseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if thumbPath.hasPrefix("http") { return URL(string: thumbPath) }
        let sep = thumbPath.hasPrefix("/") ? "" : "/"
        return URL(string: base + sep + thumbPath)
    }

    var body: some View {
        Color(white: 0.11).aspectRatio(16.0 / 9.0, contentMode: .fit)
            .overlay {
                GeometryReader { geo in
                    if let image {
                        Image(uiImage: image).resizable().scaledToFill()
                            .frame(width: geo.size.width, height: geo.size.height).clipped()
                    } else {
                        VStack(spacing: 8) {
                            Image(systemName: "play.rectangle").font(.system(size: 38, weight: .light))
                            Text(sourceBadge).font(.system(size: 16))
                        }.foregroundStyle(.white.opacity(0.45))
                         .frame(width: geo.size.width, height: geo.size.height)
                    }
                }
            }
            .overlay(alignment: .topLeading) {
                HStack(spacing: 8) {
                    Text(sourceBadge).font(.system(size: 14, weight: .semibold))
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(.black.opacity(0.72), in: Capsule())
                    if let res = resolutionBadge {
                        Text(res).font(.system(size: 14, weight: .semibold))
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(.blue.opacity(0.72), in: Capsule())
                    }
                }.padding(12)
            }
            .overlay(alignment: .bottomLeading) {
                HStack(spacing: 8) {
                    if let mark {
                        Text(mark == "PASS" ? "已标通过" : "待重修")
                            .font(.system(size: 15, weight: .bold))
                            .padding(.horizontal, 12).padding(.vertical, 5)
                            .background((mark == "PASS" ? Color.green : Color.orange).opacity(0.85), in: Capsule())
                    } else if let qc = qcBadge {
                        Text(qc).font(.system(size: 14, weight: .semibold))
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(.black.opacity(0.72), in: Capsule())
                    }
                }.padding(12)
            }
            .clipShape(RoundedRectangle(cornerRadius: 18))
            .task(id: "\(thumbPath ?? "")-\(epoch)") {
                guard let url = thumbURL else { return }
                var req = URLRequest(url: url, timeoutInterval: 10)
                req.cachePolicy = .reloadIgnoringLocalCacheData
                if let (bytes, resp) = try? await URLSession.shared.data(for: req),
                   let http = resp as? HTTPURLResponse, http.statusCode == 200,
                   let img = UIImage(data: bytes), !Task.isCancelled {
                    image = img
                }
            }
    }
}
