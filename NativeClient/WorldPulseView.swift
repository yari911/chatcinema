import SwiftUI
import UIKit
import SceneKit
import QuartzCore
import AVFoundation
import CoreImage

// MARK: - Platform-Safe tvOS Focus & Remote Helpers

private enum TVMoveDir {
    case up, down, left, right
}

private extension View {
    @ViewBuilder
    func tvFocusSection() -> some View {
        #if os(tvOS)
        self.focusSection()
        #else
        self
        #endif
    }

    @ViewBuilder
    func tvOnMove(_ handler: @escaping (TVMoveDir) -> Void) -> some View {
        #if os(tvOS)
        self.onMoveCommand { dir in
            switch dir {
            case .up: handler(.up)
            case .down: handler(.down)
            case .left: handler(.left)
            case .right: handler(.right)
            @unknown default: break
            }
        }
        #else
        self
        #endif
    }

    @ViewBuilder
    func tvOnPlayPause(_ action: @escaping () -> Void) -> some View {
        #if os(tvOS)
        self.onPlayPauseCommand(perform: action)
        #else
        self
        #endif
    }

    @ViewBuilder
    func tvOnExit(_ action: @escaping () -> Void) -> some View {
        #if os(tvOS)
        self.onExitCommand(perform: action)
        #else
        self
        #endif
    }
}

struct WorldPulseView: View {
    let edgeBaseURL: URL
    let onClose: () -> Void

    private enum FocusTarget: Hashable {
        case pillar(WorldPulsePillar)
        case jumpList
        case refresh
        case tour
        case close

        case warFilter(WorldPulseFilter)
        case mysteryFilter(MysteryFilter)
        case historyPrev
        case historyToday
        case historyNext
        case historyFilter(HistoryFilter)

        case globeBridge

        case newsCat(WarRoomNewsCategory)
        case newsRow(String)
        case chokeRow(String)
        case quakeRow(String)

        case readerDown
        case readerUp
        case readerTop
        case readerAudio
        case readerNext

        case mysteryRow(String)
        case historyRow(String)
    }

    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var focusedTarget: FocusTarget?

    @State private var pillar: WorldPulsePillar
    @State private var snapshot: WorldPulseSnapshot = .offlineFallback
    @State private var filter: WorldPulseFilter = .all
    @State private var newsCategory: WarRoomNewsCategory = .all
    @State private var selectedIndex: Int = 0
    @State private var selectedNewsID: String? = nil
    @State private var selectedChokepointID: String? = nil
    @State private var selectedQuakeID: String? = nil
    @State private var yawDeg: Double = -112.0
    @State private var pitchDeg: Double = 22.0
    @State private var isAutoTouring: Bool = true
    @State private var isLoading: Bool = true
    @State private var isRefreshing: Bool = false
    @State private var utcStamp: Date = Date()
    @State private var focusRevision: Int = 0
    @State private var toastText: String? = nil

    @State private var mysterySnapshot: MysteryAtlasSnapshot = .offlineFallback
    @State private var mysteryFilter: MysteryFilter = .all
    @State private var mysterySelectedIndex: Int = 0
    @State private var mysteryLoading: Bool = true
    @State private var mysteryYawDeg: Double = -102.0
    @State private var mysteryPitchDeg: Double = 14.0
    @State private var mysteryFocusRevision: Int = 0
    @State private var readerParaIndex: Int = 0

    @State private var historySnapshot: HistoryTodaySnapshot = .offlineFallback
    @State private var historyDate: HistoryDateCursor = .today()
    @State private var lastAutoToday: HistoryDateCursor = .today()
    @State private var historyFilter: HistoryFilter = .all
    @State private var historySelectedIndex: Int = 0
    @State private var historyLoading: Bool = true
    @State private var historyYawDeg: Double = -112.0
    @State private var historyPitchDeg: Double = 24.0
    @State private var historyFocusRevision: Int = 0
    @State private var historyParaIndex: Int = 0
    @State private var historyAudioMuted: Bool = true

    private let refreshTimer = Timer.publish(every: 60, on: .main, in: .common).autoconnect()
    private let tourTimer = Timer.publish(every: 12, on: .main, in: .common).autoconnect()

    init(edgeBaseURL: URL, initialPillar: WorldPulsePillar = .globalWarRoom, onClose: @escaping () -> Void) {
        self.edgeBaseURL = edgeBaseURL
        self.onClose = onClose
        _pillar = State(initialValue: initialPillar)
    }

    private var visiblePoints: [WorldPulsePoint] {
        snapshot.filteredPoints(for: filter)
    }

    private var globePoints: [WorldPulsePoint] {
        var pts = visiblePoints
        if let n = activeNewsItem, let lat = n.lat, let lon = n.lon {
            pts.append(
                WorldPulsePoint(
                    id: "sel-news-\(n.id)",
                    lat: lat,
                    lon: lon,
                    category: "aviation",
                    subkind: "news",
                    severity: n.severity,
                    title: n.title,
                    metric: "\(n.source) · \(n.age_label)",
                    magnitude: nil
                )
            )
        }
        return pts
    }

    private var visibleArcs: [WorldPulseArc] {
        snapshot.filteredArcs(for: filter)
    }

    private var visibleNews: [WorldPulseNewsItem] {
        snapshot.filteredNews(for: newsCategory)
    }

    private var activeNewsItem: WorldPulseNewsItem? {
        guard let id = selectedNewsID else { return nil }
        return snapshot.live_news.first(where: { $0.id == id })
    }

    private var activeChokepoint: WorldPulseChokepointItem? {
        guard let id = selectedChokepointID else { return nil }
        return snapshot.chokepoints.first(where: { $0.id == id })
    }

    private var activeQuake: WorldPulseQuakeItem? {
        guard let id = selectedQuakeID else { return nil }
        return snapshot.recent_quakes.first(where: { $0.id == id })
    }

    private var activePoint: WorldPulsePoint? {
        let pts = visiblePoints
        guard !pts.isEmpty else { return nil }
        return pts[selectedIndex % pts.count]
    }

    private var globeSelectedID: String? {
        if let n = activeNewsItem, n.lat != nil, n.lon != nil {
            return "sel-news-\(n.id)"
        }
        if let cp = activeChokepoint {
            return "cp-\(cp.id)"
        }
        if let q = activeQuake {
            return q.id
        }
        return activePoint?.id
    }

    private var sortedChokepoints: [WorldPulseChokepointItem] {
        snapshot.chokepoints.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            return $0.name_zh < $1.name_zh
        }
    }

    private var visibleMysteryItems: [MysteryDossierItem] {
        mysterySnapshot.filteredItems(for: mysteryFilter)
    }

    private var activeMysteryItem: MysteryDossierItem? {
        let items = visibleMysteryItems
        guard !items.isEmpty else { return nil }
        return items[mysterySelectedIndex % items.count]
    }

    private var visibleHistoryEvents: [HistoryEventItem] {
        historySnapshot.filteredEvents(for: historyFilter)
    }

    private var activeHistoryEvent: HistoryEventItem? {
        let items = visibleHistoryEvents
        guard !items.isEmpty else { return nil }
        return items[historySelectedIndex % items.count]
    }

    private var subsolarLabel: String {
        let sp = WorldPulseMath.subsolarPoint(at: utcStamp)
        let ns = sp.latDeg >= 0 ? "N" : "S"
        let ew = sp.lonDeg >= 0 ? "E" : "W"
        return String(format: "SOLAR %.1f°%@ %.1f°%@", abs(sp.latDeg), ns, abs(sp.lonDeg), ew)
    }

    private var currentPillarAccent: Color {
        switch pillar {
        case .globalWarRoom: return Color(red: 0.30, green: 0.78, blue: 1.0)
        case .mysteryAtlas: return WorldPulsePalette.occultLey
        case .historyToday: return WorldPulsePalette.historyGold
        }
    }

    var body: some View {
        ZStack {
            if pillar == .mysteryAtlas {
                mysteryAtlasBody
            } else if pillar == .historyToday {
                historyTodayBody
            } else {
                warRoomBentoBody
            }
        }
        .task {
            async let p: Void = loadPulse(force: false)
            async let m: Void = loadMysteryAtlas(force: false)
            async let h: Void = loadHistoryToday(date: historyDate, force: false)
            _ = await (p, m, h)
            if focusedTarget == nil {
                jumpToPrimaryList()
            }
        }
        .onReceive(refreshTimer) { _ in
            utcStamp = Date()
            if checkNaturalDayRollover() {
                return
            }
            if pillar == .mysteryAtlas {
                Task { await loadMysteryAtlas(force: false) }
            } else if pillar == .historyToday {
                if historySnapshot.stale || historySnapshot.events.count <= 1 || historySnapshot.month != historyDate.month || historySnapshot.day != historyDate.day {
                    Task { await loadHistoryToday(date: historyDate, force: false) }
                }
            } else {
                Task { await loadPulse(force: false) }
            }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                utcStamp = Date()
                if !checkNaturalDayRollover() {
                    Task {
                        async let p: Void = loadPulse(force: false)
                        async let m: Void = loadMysteryAtlas(force: false)
                        async let h: Void = loadHistoryToday(date: historyDate, force: false)
                        _ = await (p, m, h)
                    }
                }
            }
        }
        .onReceive(tourTimer) { _ in
            guard isAutoTouring else { return }
            if pillar == .mysteryAtlas {
                let items = visibleMysteryItems
                guard !items.isEmpty else { return }
                mysterySelectedIndex = (mysterySelectedIndex + 1) % items.count
                readerParaIndex = 0
                focusMysteryGlobe(on: items[mysterySelectedIndex])
            } else if pillar == .historyToday {
                let items = visibleHistoryEvents
                guard !items.isEmpty else { return }
                historySelectedIndex = (historySelectedIndex + 1) % items.count
                historyParaIndex = 0
                focusHistoryGlobe(on: items[historySelectedIndex])
            } else {
                let tourPts = prioritizedTourPoints()
                guard !tourPts.isEmpty else { return }
                let currentID = activePoint?.id
                let nextIdx: Int
                if let cur = currentID, let found = tourPts.firstIndex(where: { $0.id == cur }) {
                    nextIdx = (found + 1) % tourPts.count
                } else {
                    nextIdx = 0
                }
                let target = tourPts[nextIdx]
                if let idx = visiblePoints.firstIndex(where: { $0.id == target.id }) {
                    clearManualSelection()
                    selectedIndex = idx
                    focusGlobe(lat: target.lat, lon: target.lon)
                }
            }
        }
        .tvOnPlayPause {
            isAutoTouring.toggle()
            showToast(isAutoTouring ? "已恢复平滑自动巡航" : "已定格地球，方便阅读")
        }
        .tvOnExit {
            onClose()
        }
    }

    private func jumpToPrimaryList() {
        switch pillar {
        case .mysteryAtlas:
            if let item = activeMysteryItem ?? visibleMysteryItems.first {
                focusedTarget = .mysteryRow(item.id)
            } else {
                focusedTarget = .readerDown
            }
        case .historyToday:
            if let item = activeHistoryEvent ?? visibleHistoryEvents.first {
                focusedTarget = .historyRow(item.id)
            } else {
                focusedTarget = .readerDown
            }
        case .globalWarRoom:
            if let cp = activeChokepoint ?? sortedChokepoints.first {
                focusedTarget = .chokeRow(cp.id)
            } else if let n = activeNewsItem ?? visibleNews.first {
                focusedTarget = .newsRow(n.id)
            }
        }
    }

    // MARK: - 2-Row 10-Foot Header (Zero Clipping, Deterministic ▼ Routing)

    private var headerRow1: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                ForEach(WorldPulsePillar.allCases) { p in
                    let accent = (p == .historyToday)
                        ? WorldPulsePalette.historyGold
                        : (p == .mysteryAtlas ? WorldPulsePalette.occultLey : Color(red: 0.30, green: 0.78, blue: 1.0))
                    TenFootPillButton(
                        title: p.shortLabel,
                        fontSize: 23,
                        horizontalPadding: 20,
                        verticalPadding: 9,
                        active: pillar == p,
                        accent: accent,
                        isFocused: focusedTarget == .pillar(p)
                    ) {
                        pillar = p
                        isAutoTouring = true
                        if p == .mysteryAtlas {
                            if let first = visibleMysteryItems.first { focusMysteryGlobe(on: first) }
                            Task { await loadMysteryAtlas(force: false) }
                        } else if p == .historyToday {
                            if let first = visibleHistoryEvents.first { focusHistoryGlobe(on: first) }
                            Task { await loadHistoryToday(date: historyDate, force: false) }
                        } else {
                            Task { await loadPulse(force: false) }
                        }
                    }
                    .focused($focusedTarget, equals: .pillar(p))
                }
            }

            Spacer(minLength: 8)

            // Compact live status badge
            HStack(spacing: 8) {
                Circle()
                    .fill(statusBadgeIsStale ? Color.orange : Color(red: 0.22, green: 0.90, blue: 0.58))
                    .frame(width: 10, height: 10)
                Text(statusBadgeText)
                    .font(.system(size: 19, weight: .bold, design: .monospaced))
                    .foregroundStyle(Color(red: 0.90, green: 0.96, blue: 1.0))
                    .lineLimit(1)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(Color(red: 0.04, green: 0.07, blue: 0.12).opacity(0.86), in: Capsule())
            .overlay(Capsule().stroke(currentPillarAccent.opacity(0.36), lineWidth: 1.2))

            TenFootPillButton(
                title: "📋 选入目录",
                fontSize: 21,
                horizontalPadding: 16,
                verticalPadding: 8,
                active: false,
                accent: currentPillarAccent,
                isFocused: focusedTarget == .jumpList
            ) {
                jumpToPrimaryList()
            }
            .focused($focusedTarget, equals: .jumpList)

            TenFootPillButton(
                title: "⟳ 刷新",
                fontSize: 21,
                horizontalPadding: 16,
                verticalPadding: 8,
                active: false,
                accent: currentPillarAccent,
                isFocused: focusedTarget == .refresh
            ) {
                if pillar == .mysteryAtlas {
                    showToast("正在刷新火球与全球异闻…")
                    Task { await loadMysteryAtlas(force: true) }
                } else if pillar == .historyToday {
                    showToast("正在刷新 \(historyDate.label) 史料…")
                    Task { await loadHistoryToday(date: historyDate, force: true) }
                } else {
                    showToast("正在刷新全球实时战情…")
                    Task { await loadPulse(force: true) }
                }
            }
            .focused($focusedTarget, equals: .refresh)

            TenFootPillButton(
                title: isAutoTouring ? "巡航中 · 暂停" : "恢复巡航",
                fontSize: 21,
                horizontalPadding: 16,
                verticalPadding: 8,
                active: !isAutoTouring,
                accent: currentPillarAccent,
                isFocused: focusedTarget == .tour
            ) {
                isAutoTouring.toggle()
            }
            .focused($focusedTarget, equals: .tour)

            TenFootPillButton(
                title: "返回影院",
                fontSize: 21,
                horizontalPadding: 18,
                verticalPadding: 8,
                prominent: true,
                accent: Color(red: 0.34, green: 0.72, blue: 1.0),
                isFocused: focusedTarget == .close
            ) {
                onClose()
            }
            .focused($focusedTarget, equals: .close)
        }
        .frame(height: 52)
        .tvFocusSection()
    }

    private var statusBadgeIsStale: Bool {
        switch pillar {
        case .mysteryAtlas: return mysterySnapshot.stale
        case .historyToday: return historySnapshot.stale
        case .globalWarRoom: return snapshot.stale
        }
    }

    private var statusBadgeText: String {
        switch pillar {
        case .mysteryAtlas:
            return mysteryLoading ? "SYNC…" : "\(mysterySnapshot.displayLiveTimestamp) · 卷宗 \(mysterySnapshot.dossiers.count)"
        case .historyToday:
            return historyLoading ? "SYNC…" : "\(historySnapshot.displayLiveTimestamp) · \(historySnapshot.date_label)(\(historySnapshot.counts.total))"
        case .globalWarRoom:
            return isLoading ? "SYNC…" : (isRefreshing ? "强制刷新中…" : "\(snapshot.displayLiveTimestamp) · 新闻 \(snapshot.live_news.count)")
        }
    }

    // MARK: - Native 4K 3-Column Bento War Room

    private var warRoomBentoBody: some View {
        ZStack {
            RadialGradient(
                colors: [
                    Color(red: 0.022, green: 0.040, blue: 0.072),
                    Color(red: 0.008, green: 0.014, blue: 0.026),
                    Color(red: 0.003, green: 0.005, blue: 0.010)
                ],
                center: UnitPoint(x: 0.50, y: 0.48),
                startRadius: 80,
                endRadius: 1180
            )
            .ignoresSafeArea()

            VStack(spacing: 9) {
                headerRow1
                    .padding(.horizontal, 24)
                    .padding(.top, 14)

                warRoomFilterRow
                    .padding(.horizontal, 24)

                HStack(spacing: 12) {
                    leftNewsColumn
                        .frame(width: 520)
                        .frame(maxHeight: .infinity)

                    ZStack {
                        WorldPulseGlobeScene(
                            points: globePoints,
                            arcs: visibleArcs,
                            cables: snapshot.cables,
                            emphasizeCables: snapshot.emphasizeCables(for: filter),
                            selectedID: globeSelectedID,
                            yawDeg: yawDeg,
                            pitchDeg: pitchDeg,
                            focusRevision: focusRevision,
                            isAutoTouring: isAutoTouring,
                            occultTheme: false,
                            solarDate: utcStamp
                        )
                        .clipped()

                        VStack {
                            Spacer()
                            HStack(alignment: .bottom) {
                                globeCornerReadout
                                Spacer()
                                globeBridgeButton(targetLabel: "进入右栏 →") {
                                    if let cp = activeChokepoint ?? sortedChokepoints.first {
                                        focusedTarget = .chokeRow(cp.id)
                                    }
                                }
                                .tvOnMove { dir in
                                    if dir == .left, let n = activeNewsItem ?? visibleNews.first {
                                        focusedTarget = .newsRow(n.id)
                                    } else if dir == .right, let cp = activeChokepoint ?? sortedChokepoints.first {
                                        focusedTarget = .chokeRow(cp.id)
                                    }
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.bottom, 6)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                    .tvFocusSection()

                    rightTacticalColumn
                        .frame(width: 500)
                        .frame(maxHeight: .infinity)
                }
                .padding(.horizontal, 24)

                marketTickerBar
                    .frame(height: 46)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 10)
            }

            toastOverlay
        }
    }

    private var warRoomFilterRow: some View {
        HStack(spacing: 10) {
            ForEach(WorldPulseFilter.allCases) { mode in
                TenFootPillButton(
                    title: mode.rawValue,
                    fontSize: 21,
                    horizontalPadding: 18,
                    verticalPadding: 7,
                    active: filter == mode,
                    accent: Color(red: 0.30, green: 0.78, blue: 1.0),
                    isFocused: focusedTarget == .warFilter(mode)
                ) {
                    filter = mode
                    clearManualSelection()
                    selectedIndex = 0
                    if let pt = activePoint { focusGlobe(lat: pt.lat, lon: pt.lon) }
                }
                .focused($focusedTarget, equals: .warFilter(mode))
            }
            Spacer()
            Text("按 ▼ 进入新闻/海峡列表 · OK 锁定坐标")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.54))
        }
        .frame(height: 46)
        .tvFocusSection()
        .tvOnMove { dir in
            if dir == .down {
                if focusedTarget == .warFilter(.all), let n = activeNewsItem ?? visibleNews.first {
                    focusedTarget = .newsRow(n.id)
                } else if let cp = activeChokepoint ?? sortedChokepoints.first {
                    focusedTarget = .chokeRow(cp.id)
                } else if let n = visibleNews.first {
                    focusedTarget = .newsRow(n.id)
                }
            }
        }
    }

    // MARK: - Left Column: Live Chinese News Waterfall (520pt)

    private var leftNewsColumn: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Rectangle()
                    .fill(Color(red: 0.24, green: 0.82, blue: 1.0))
                    .frame(width: 4, height: 20)
                Text("实时新闻墙")
                    .font(.system(size: 21, weight: .bold))
                    .foregroundStyle(Color(red: 0.88, green: 0.96, blue: 1.0))
                Spacer()
                Text("\(visibleNews.count) 条")
                    .font(.system(size: 19, weight: .bold, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.62))
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)

            HStack(spacing: 6) {
                ForEach(WarRoomNewsCategory.allCases) { cat in
                    let accent = WorldPulsePalette.newsCategoryColor(cat.matchKey ?? "all")
                    TenFootPillButton(
                        title: cat.rawValue,
                        fontSize: 20,
                        horizontalPadding: 12,
                        verticalPadding: 6,
                        active: newsCategory == cat,
                        accent: accent,
                        isFocused: focusedTarget == .newsCat(cat),
                        expandWidth: true
                    ) {
                        newsCategory = cat
                    }
                    .focused($focusedTarget, equals: .newsCat(cat))
                }
            }
            .padding(.horizontal, 12)
            .tvFocusSection()

            Divider().background(Color.white.opacity(0.14))

            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(spacing: 8) {
                        ForEach(visibleNews) { item in
                            let isActive = (selectedNewsID == item.id)
                            let accent = WorldPulsePalette.newsCategoryColor(item.category)
                            let isRowFocused = (focusedTarget == .newsRow(item.id))
                            Button {
                                selectedNewsID = item.id
                                selectedChokepointID = nil
                                selectedQuakeID = nil
                                isAutoTouring = false
                                if let lat = item.lat, let lon = item.lon {
                                    focusGlobe(lat: lat, lon: lon)
                                }
                            } label: {
                                newsCardContent(item, isActive: isActive, isFocused: isRowFocused, accent: accent)
                            }
                            .buttonStyle(.plain)
                            .focused($focusedTarget, equals: .newsRow(item.id))
                            .id(item.id)
                        }
                        if visibleNews.isEmpty {
                            Text(isLoading ? "正在直采全球新闻…" : "当前分类暂无快讯")
                                .font(.system(size: 21, weight: .medium))
                                .foregroundStyle(.white.opacity(0.58))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 32)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 12)
                }
                .onChange(of: focusedTarget) { target in
                    if case let .newsRow(id) = target {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            proxy.scrollTo(id, anchor: .center)
                        }
                    }
                }
            }
            .tvFocusSection()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color(red: 0.030, green: 0.048, blue: 0.084).opacity(0.86), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color(red: 0.22, green: 0.56, blue: 0.78).opacity(0.28), lineWidth: 1.2))
    }

    private func newsCardContent(_ item: WorldPulseNewsItem, isActive: Bool, isFocused: Bool, accent: Color) -> some View {
        TenFootRowShell(isActive: isActive, isFocused: isFocused, accent: accent) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(item.severity == "high" ? Color(red: 1.0, green: 0.34, blue: 0.28) : accent)
                        .frame(width: 9, height: 9)
                    Text(item.source)
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(isFocused ? Color(red: 0.08, green: 0.20, blue: 0.38) : accent)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(item.age_label)
                        .font(.system(size: 18, weight: .medium, design: .monospaced))
                        .foregroundStyle(isFocused ? Color(red: 0.16, green: 0.22, blue: 0.30) : Color.white.opacity(0.60))
                }
                Text(item.title)
                    .font(.system(size: 23, weight: (isActive || isFocused) ? .bold : .semibold))
                    .foregroundStyle(isFocused ? Color.black : Color.white.opacity(0.96))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Text("\(item.country_flag) \(item.location_zh)")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(isFocused ? Color(red: 0.18, green: 0.24, blue: 0.34) : Color.white.opacity(0.62))
                    .lineLimit(1)
            }
        }
    }

    // MARK: - Right Column: Focus Detail + Chokepoints + 24h Quakes (500pt)

    private var rightTacticalColumn: some View {
        VStack(spacing: 10) {
            focusDetailCard
                .frame(maxWidth: .infinity)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Rectangle().fill(WorldPulsePalette.chokepoint).frame(width: 4, height: 20)
                    Text("⚓ 战略海峡咽喉")
                        .font(.system(size: 21, weight: .bold))
                        .foregroundStyle(Color(red: 0.99, green: 0.90, blue: 0.74))
                    Spacer()
                    Text("\(sortedChokepoints.count)")
                        .font(.system(size: 19, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.58))
                }
                .padding(.horizontal, 14)
                .padding(.top, 10)

                Divider().background(Color.white.opacity(0.10))

                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: false) {
                        LazyVStack(spacing: 6) {
                            ForEach(sortedChokepoints) { cp in
                                let isActive = (selectedChokepointID == cp.id)
                                let stColor = WorldPulsePalette.chokepointStatusColor(cp.status)
                                let isRowFocused = (focusedTarget == .chokeRow(cp.id))
                                Button {
                                    selectedNewsID = nil
                                    selectedQuakeID = nil
                                    selectedChokepointID = cp.id
                                    isAutoTouring = false
                                    focusGlobe(lat: cp.lat, lon: cp.lon)
                                } label: {
                                    chokepointRowContent(cp, isActive: isActive, isFocused: isRowFocused, statusColor: stColor)
                                }
                                .buttonStyle(.plain)
                                .focused($focusedTarget, equals: .chokeRow(cp.id))
                                .id(cp.id)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.bottom, 8)
                    }
                    .onChange(of: focusedTarget) { target in
                        if case let .chokeRow(id) = target {
                            withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .center) }
                        }
                    }
                }
            }
            .tvFocusSection()
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(Color(red: 0.030, green: 0.048, blue: 0.084).opacity(0.86), in: RoundedRectangle(cornerRadius: 15))
            .overlay(RoundedRectangle(cornerRadius: 15).stroke(WorldPulsePalette.chokepoint.opacity(0.28), lineWidth: 1.2))

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Rectangle().fill(WorldPulsePalette.quake).frame(width: 4, height: 20)
                    Text("🌋 24h 全球强震")
                        .font(.system(size: 21, weight: .bold))
                        .foregroundStyle(Color(red: 1.0, green: 0.82, blue: 0.78))
                    Spacer()
                    Text("\(snapshot.recent_quakes.count)")
                        .font(.system(size: 19, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.58))
                }
                .padding(.horizontal, 14)
                .padding(.top, 10)

                Divider().background(Color.white.opacity(0.10))

                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: false) {
                        LazyVStack(spacing: 6) {
                            ForEach(snapshot.recent_quakes) { q in
                                let isActive = (selectedQuakeID == q.id)
                                let qColor = WorldPulsePalette.quakeColor(severity: q.severity)
                                let isRowFocused = (focusedTarget == .quakeRow(q.id))
                                Button {
                                    selectedNewsID = nil
                                    selectedChokepointID = nil
                                    selectedQuakeID = q.id
                                    isAutoTouring = false
                                    focusGlobe(lat: q.lat, lon: q.lon)
                                } label: {
                                    quakeRowContent(q, isActive: isActive, isFocused: isRowFocused, accent: qColor)
                                }
                                .buttonStyle(.plain)
                                .focused($focusedTarget, equals: .quakeRow(q.id))
                                .id(q.id)
                            }
                            if snapshot.recent_quakes.isEmpty {
                                Text("暂未拉取到近 24h 强震数据")
                                    .font(.system(size: 19))
                                    .foregroundStyle(.white.opacity(0.50))
                                    .padding(.vertical, 16)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.bottom, 8)
                    }
                    .onChange(of: focusedTarget) { target in
                        if case let .quakeRow(id) = target {
                            withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .center) }
                        }
                    }
                }
            }
            .tvFocusSection()
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(Color(red: 0.030, green: 0.048, blue: 0.084).opacity(0.86), in: RoundedRectangle(cornerRadius: 15))
            .overlay(RoundedRectangle(cornerRadius: 15).stroke(WorldPulsePalette.quake.opacity(0.28), lineWidth: 1.2))
        }
    }

    @ViewBuilder
    private var focusDetailCard: some View {
        if let n = activeNewsItem {
            let accent = WorldPulsePalette.newsCategoryColor(n.category)
            detailCardShell(
                tag: "快讯 · \(n.source)",
                badge: n.age_label,
                title: n.title,
                metric: "\(n.country_flag) \(n.location_zh) · \(n.ts)",
                accent: accent
            )
        } else if let cp = activeChokepoint {
            let accent = WorldPulsePalette.chokepointStatusColor(cp.status)
            detailCardShell(
                tag: "战略咽喉",
                badge: "\(cp.status.uppercased()) · \(cp.score)",
                title: cp.name_zh,
                metric: cp.desc_zh.isEmpty ? cp.live_note : cp.desc_zh,
                accent: accent
            )
        } else if let q = activeQuake {
            let accent = WorldPulsePalette.quakeColor(severity: q.severity)
            detailCardShell(
                tag: "USGS 地震 · \(q.age_label)",
                badge: String(format: "M%.1f", q.magnitude),
                title: q.place,
                metric: String(format: "震源深度 %.1f km · %@", q.depth_km, q.ts),
                accent: accent
            )
        } else if let pt = activePoint {
            let accent = WorldPulsePalette.color(for: pt)
            let tag: String = pt.isChokepoint ? "战略咽喉" : (pt.subkind == "earthquake" ? "地震实测" : (pt.category == "market" ? "金融枢纽" : "全球节点"))
            detailCardShell(
                tag: tag,
                badge: pt.severity.uppercased(),
                title: pt.title,
                metric: pt.metric,
                accent: accent
            )
        } else {
            Text("正在初始化全球态势目标…")
                .font(.system(size: 21, weight: .medium))
                .foregroundStyle(.white.opacity(0.65))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .background(Color(red: 0.035, green: 0.052, blue: 0.088).opacity(0.86), in: RoundedRectangle(cornerRadius: 15))
        }
    }

    private func detailCardShell(
        tag: String,
        badge: String,
        title: String,
        metric: String,
        accent: Color
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle().fill(accent).frame(width: 9, height: 9)
                Text(tag)
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(accent)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(badge)
                    .font(.system(size: 18, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                    .background(accent.opacity(0.24), in: Capsule())
                    .foregroundStyle(accent)
            }
            Text(title)
                .font(.system(size: 30, weight: .bold))
                .foregroundStyle(.white)
                .lineLimit(2)
            Text(metric)
                .font(.system(size: 21, weight: .regular))
                .foregroundStyle(Color(red: 0.90, green: 0.93, blue: 0.97))
                .lineLimit(2)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(red: 0.035, green: 0.055, blue: 0.095).opacity(0.90), in: RoundedRectangle(cornerRadius: 15))
        .overlay(RoundedRectangle(cornerRadius: 15).stroke(accent.opacity(0.46), lineWidth: 1.4))
    }

    private func chokepointRowContent(_ cp: WorldPulseChokepointItem, isActive: Bool, isFocused: Bool, statusColor: Color) -> some View {
        TenFootRowShell(isActive: isActive, isFocused: isFocused, accent: statusColor) {
            HStack(spacing: 10) {
                Text(cp.status.uppercased())
                    .font(.system(size: 17, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(isFocused ? statusColor.opacity(0.22) : statusColor.opacity(0.26), in: RoundedRectangle(cornerRadius: 6))
                    .foregroundStyle(isFocused ? Color.black : statusColor)
                    .frame(width: 78)
                VStack(alignment: .leading, spacing: 3) {
                    Text(cp.name_zh)
                        .font(.system(size: 23, weight: (isActive || isFocused) ? .bold : .semibold))
                        .foregroundStyle(isFocused ? Color.black : Color.white.opacity(0.96))
                        .lineLimit(1)
                    Text(cp.live_note)
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(isFocused ? Color(red: 0.18, green: 0.24, blue: 0.34) : Color.white.opacity(0.62))
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Text("\(cp.score)")
                    .font(.system(size: 22, weight: .bold, design: .monospaced))
                    .foregroundStyle(isFocused ? Color.black : statusColor)
            }
        }
    }

    private func quakeRowContent(_ q: WorldPulseQuakeItem, isActive: Bool, isFocused: Bool, accent: Color) -> some View {
        TenFootRowShell(isActive: isActive, isFocused: isFocused, accent: accent) {
            HStack(spacing: 10) {
                Text(String(format: "M%.1f", q.magnitude))
                    .font(.system(size: 19, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(isFocused ? accent.opacity(0.24) : accent.opacity(0.26), in: RoundedRectangle(cornerRadius: 6))
                    .foregroundStyle(isFocused ? Color.black : accent)
                    .frame(width: 78)
                VStack(alignment: .leading, spacing: 3) {
                    Text(q.place)
                        .font(.system(size: 23, weight: (isActive || isFocused) ? .bold : .semibold))
                        .foregroundStyle(isFocused ? Color.black : Color.white.opacity(0.96))
                        .lineLimit(1)
                    Text(String(format: "深 %.0fkm · %@", q.depth_km, q.age_label))
                        .font(.system(size: 18, weight: .medium, design: .monospaced))
                        .foregroundStyle(isFocused ? Color(red: 0.18, green: 0.24, blue: 0.34) : Color.white.opacity(0.62))
                        .lineLimit(1)
                }
                Spacer(minLength: 2)
            }
        }
    }

    // MARK: - 👻 Mystery & Global Folklore / Ghost / UFO Atlas

    private var mysteryAtlasBody: some View {
        ZStack {
            RadialGradient(
                colors: [
                    Color(red: 0.055, green: 0.024, blue: 0.072),
                    Color(red: 0.016, green: 0.010, blue: 0.028),
                    Color(red: 0.005, green: 0.003, blue: 0.010)
                ],
                center: UnitPoint(x: 0.29, y: 0.48),
                startRadius: 90,
                endRadius: 1180
            )
            .ignoresSafeArea()

            VStack(spacing: 9) {
                headerRow1
                    .padding(.horizontal, 24)
                    .padding(.top, 14)

                mysteryFilterRow
                    .padding(.horizontal, 24)

                HStack(spacing: 16) {
                    ZStack {
                        WorldPulseGlobeScene(
                            points: visibleMysteryItems.map { $0.asWorldPulsePoint },
                            arcs: mysterySnapshot.ley_lines.map { $0.asWorldPulseArc },
                            cables: [],
                            emphasizeCables: false,
                            selectedID: activeMysteryItem?.id,
                            yawDeg: mysteryYawDeg,
                            pitchDeg: mysteryPitchDeg,
                            focusRevision: mysteryFocusRevision,
                            isAutoTouring: isAutoTouring,
                            occultTheme: true,
                            solarDate: utcStamp
                        )
                        .clipped()

                        VStack {
                            Spacer()
                            HStack(alignment: .bottom) {
                                mysteryCornerLegend
                                Spacer()
                                globeBridgeButton(targetLabel: "选入目录 →") {
                                    jumpToPrimaryList()
                                }
                                .tvOnMove { dir in
                                    if dir == .right { jumpToPrimaryList() }
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.bottom, 6)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                    .tvFocusSection()

                    mysteryDossierColumn
                        .frame(width: 740)
                        .frame(maxHeight: .infinity)
                }
                .padding(.horizontal, 24)

                mysteryBottomBar
                    .frame(height: 46)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 10)
            }

            toastOverlay
        }
    }

    private var mysteryFilterRow: some View {
        HStack(spacing: 10) {
            ForEach(MysteryFilter.allCases) { mf in
                TenFootPillButton(
                    title: mf.rawValue,
                    fontSize: 21,
                    horizontalPadding: 18,
                    verticalPadding: 7,
                    active: mysteryFilter == mf,
                    accent: WorldPulsePalette.occultLey,
                    isFocused: focusedTarget == .mysteryFilter(mf)
                ) {
                    mysteryFilter = mf
                    mysterySelectedIndex = 0
                    readerParaIndex = 0
                    if let first = visibleMysteryItems.first {
                        focusMysteryGlobe(on: first)
                    }
                }
                .focused($focusedTarget, equals: .mysteryFilter(mf))
            }
            Spacer()
            Text("按 ▼ 直达右侧目录")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.55))
        }
        .frame(height: 46)
        .tvFocusSection()
        .tvOnMove { dir in
            if dir == .down {
                if let target = activeMysteryItem ?? visibleMysteryItems.first {
                    focusedTarget = .mysteryRow(target.id)
                } else {
                    focusedTarget = .readerDown
                }
            }
        }
    }

    private var mysteryCornerLegend: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 14) {
                statDot(color: WorldPulsePalette.occultGhost, text: "怪谈/凶宅")
                statDot(color: WorldPulsePalette.occultUfo, text: "UFO/解密")
                statDot(color: WorldPulsePalette.occultFireball, text: "火球/天象")
                statDot(color: WorldPulsePalette.occultLey, text: "结界 \(mysterySnapshot.ley_lines.count)")
            }
            Text("东南亚 \(mysterySnapshot.counts.southeast_asia) · 日韩 \(mysterySnapshot.counts.japan_korea) · 各国 \(mysterySnapshot.counts.world_folklore) · 解密 \(mysterySnapshot.counts.uap_declassified)")
                .font(.system(size: 18, weight: .semibold, design: .monospaced))
                .foregroundStyle(Color.white.opacity(0.76))
                .lineLimit(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(red: 0.04, green: 0.02, blue: 0.06).opacity(0.84), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(WorldPulsePalette.occultLey.opacity(0.36), lineWidth: 1.2))
    }

    private var mysteryDossierColumn: some View {
        VStack(spacing: 10) {
            if let item = activeMysteryItem {
                mysteryStoryReaderCard(item)
                    .frame(maxHeight: 570)
                    .layoutPriority(1)
            } else {
                Text("正在加载全球怪谈与 UFO 档案…")
                    .font(.system(size: 23, weight: .medium))
                    .foregroundStyle(.white.opacity(0.70))
                    .frame(maxWidth: .infinity, minHeight: 200)
                    .background(Color(red: 0.05, green: 0.025, blue: 0.07).opacity(0.86), in: RoundedRectangle(cornerRadius: 16))
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Rectangle().fill(WorldPulsePalette.occultGhost).frame(width: 4, height: 20)
                    Text("百鬼与异象目录")
                        .font(.system(size: 21, weight: .bold))
                        .foregroundStyle(Color(red: 0.98, green: 0.88, blue: 0.84))
                    Spacer()
                    Text(mysteryLoading ? "SYNC…" : "\(mysterySelectedIndex + 1) / \(max(1, visibleMysteryItems.count))")
                        .font(.system(size: 20, weight: .bold, design: .monospaced))
                        .foregroundStyle(Color.white.opacity(0.70))
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)

                Divider().background(Color.white.opacity(0.12))

                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(spacing: 7) {
                            ForEach(Array(visibleMysteryItems.enumerated()), id: \.element.id) { idx, item in
                                let isActive = (item.id == activeMysteryItem?.id)
                                let isRowFocused = (focusedTarget == .mysteryRow(item.id))
                                let accent = WorldPulsePalette.mysteryColor(for: item)
                                Button {
                                    mysterySelectedIndex = idx
                                    readerParaIndex = 0
                                    isAutoTouring = false
                                    focusMysteryGlobe(on: item)
                                } label: {
                                    mysteryListRow(item, isActive: isActive, isFocused: isRowFocused, accent: accent)
                                }
                                .buttonStyle(.plain)
                                .focused($focusedTarget, equals: .mysteryRow(item.id))
                                .id(item.id)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                    }
                    .onChange(of: activeMysteryItem?.id) { newID in
                        if let newID {
                            withAnimation(.easeInOut(duration: 0.22)) { proxy.scrollTo(newID, anchor: .center) }
                        }
                    }
                    .onChange(of: focusedTarget) { target in
                        if case let .mysteryRow(id) = target {
                            withAnimation(.easeInOut(duration: 0.18)) { proxy.scrollTo(id, anchor: .center) }
                        }
                    }
                }
                .tvFocusSection()
                .tvOnMove { dir in
                    if dir == .left {
                        focusedTarget = .globeBridge
                    } else if dir == .up,
                              case let .mysteryRow(fid) = focusedTarget,
                              fid == visibleMysteryItems.first?.id {
                        focusedTarget = .readerDown
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(Color(red: 0.042, green: 0.022, blue: 0.062).opacity(0.88), in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(WorldPulsePalette.occultLey.opacity(0.32), lineWidth: 1.2))
        }
    }

    private func mysteryStoryReaderCard(_ item: MysteryDossierItem) -> some View {
        let accent = WorldPulsePalette.mysteryColor(for: item)
        let paras = item.storyParagraphs
        let imgURL = item.resolvedImageURL(edgeBaseURL: edgeBaseURL)
        let showTaboo = !item.is_live && !item.taboo.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return VStack(alignment: .leading, spacing: 6) {
            if let imgURL {
                KenBurnsHistoricalPhotoView(
                    url: imgURL,
                    caption: "\(item.country_flag) \(item.location)",
                    fallbackEmoji: item.country_flag,
                    accent: accent
                )
                .frame(height: 172)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(accent.opacity(0.38), lineWidth: 1.2))
            }

            // Compact clean metadata header (1 line, zero redundant boilerplate on LIVE)
            HStack(spacing: 10) {
                Text("\(item.country_flag) \(item.location)")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(Color(red: 0.98, green: 0.92, blue: 0.86))
                    .lineLimit(1)
                if item.is_live {
                    let newColor = Color(red: 0.16, green: 0.95, blue: 0.68)
                    let pillColor = item.isNew48h ? newColor : accent
                    Text(item.isNew48h ? "✨ \(item.displayLiveBadge)" : "LIVE · \(item.source)")
                        .font(.system(size: 18, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 2)
                        .background(pillColor.opacity(0.28), in: Capsule())
                        .foregroundStyle(pillColor)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Text(item.is_live ? item.era : "\(item.era) · \(item.starsText)")
                    .font(.system(size: 19, weight: .bold, design: .monospaced))
                    .foregroundStyle(accent)
                    .lineLimit(1)
            }

            Text(item.title)
                .font(.system(size: 34, weight: .bold))
                .foregroundStyle(.white)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            ScrollViewReader { readerProxy in
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(paras.enumerated()), id: \.offset) { pIdx, pText in
                            Text(pText)
                                .font(.system(size: 25, weight: .regular))
                                .lineSpacing(5)
                                .fixedSize(horizontal: false, vertical: true)
                                .foregroundStyle(Color(red: 0.953, green: 0.965, blue: 0.980))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id("para-\(pIdx)")
                        }

                        if showTaboo {
                            HStack(alignment: .top, spacing: 8) {
                                Text("⚠")
                                    .font(.system(size: 20, weight: .bold))
                                    .foregroundStyle(Color(red: 1.0, green: 0.74, blue: 0.28))
                                Text(item.taboo)
                                    .font(.system(size: 20, weight: .medium))
                                    .foregroundStyle(Color(red: 1.0, green: 0.87, blue: 0.60))
                                    .lineSpacing(4)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color(red: 0.24, green: 0.12, blue: 0.04).opacity(0.60), in: RoundedRectangle(cornerRadius: 10))
                            .id("para-taboo")
                        }
                    }
                    .padding(.trailing, 8)
                    .padding(.bottom, 18)
                }
                .frame(minHeight: 206, maxHeight: imgURL == nil ? .infinity : 206, alignment: .top)
                .onChange(of: item.id) { _ in
                    readerParaIndex = 0
                    readerProxy.scrollTo("para-0", anchor: .top)
                }
                .onChange(of: readerParaIndex) { idx in
                    withAnimation(.easeInOut(duration: 0.26)) {
                        if showTaboo && idx >= paras.count {
                            readerProxy.scrollTo("para-taboo", anchor: .bottom)
                        } else {
                            let safeIdx = max(0, min(idx, max(0, paras.count - 1)))
                            readerProxy.scrollTo("para-\(safeIdx)", anchor: .top)
                        }
                    }
                }
            }

            HStack(spacing: 10) {
                TenFootPillButton(
                    title: "📖 下翻",
                    fontSize: 21,
                    horizontalPadding: 13,
                    verticalPadding: 5,
                    accent: accent,
                    isFocused: focusedTarget == .readerDown
                ) {
                    isAutoTouring = false
                    let maxIdx = showTaboo ? paras.count : max(0, paras.count - 1)
                    readerParaIndex = (readerParaIndex < maxIdx) ? (readerParaIndex + 1) : 0
                }
                .focused($focusedTarget, equals: .readerDown)

                TenFootPillButton(
                    title: "⬆️ 上翻",
                    fontSize: 21,
                    horizontalPadding: 13,
                    verticalPadding: 5,
                    accent: accent,
                    isFocused: focusedTarget == .readerUp
                ) {
                    isAutoTouring = false
                    readerParaIndex = max(0, readerParaIndex - 1)
                }
                .focused($focusedTarget, equals: .readerUp)

                TenFootPillButton(
                    title: "⏫ 卷首",
                    fontSize: 21,
                    horizontalPadding: 13,
                    verticalPadding: 5,
                    accent: accent,
                    isFocused: focusedTarget == .readerTop
                ) {
                    isAutoTouring = false
                    readerParaIndex = 0
                }
                .focused($focusedTarget, equals: .readerTop)

                Spacer()

                TenFootPillButton(
                    title: "下一条 →",
                    fontSize: 21,
                    horizontalPadding: 13,
                    verticalPadding: 5,
                    prominent: true,
                    accent: accent,
                    isFocused: focusedTarget == .readerNext
                ) {
                    let items = visibleMysteryItems
                    guard !items.isEmpty else { return }
                    mysterySelectedIndex = (mysterySelectedIndex + 1) % items.count
                    readerParaIndex = 0
                    focusMysteryGlobe(on: items[mysterySelectedIndex])
                }
                .focused($focusedTarget, equals: .readerNext)
            }
            .tvFocusSection()
            .tvOnMove { dir in
                if dir == .down, let target = activeMysteryItem ?? visibleMysteryItems.first {
                    focusedTarget = .mysteryRow(target.id)
                } else if dir == .left && focusedTarget == .readerDown {
                    focusedTarget = .globeBridge
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(Color(red: 0.052, green: 0.025, blue: 0.075).opacity(0.92), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(accent.opacity(0.48), lineWidth: 1.4))
    }

    private func mysteryListRow(_ item: MysteryDossierItem, isActive: Bool, isFocused: Bool, accent: Color) -> some View {
        TenFootRowShell(isActive: isActive, isFocused: isFocused, accent: accent) {
            HStack(spacing: 12) {
                Text(item.country_flag)
                    .font(.system(size: 24))
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(item.title)
                            .font(.system(size: 23, weight: (isActive || isFocused) ? .bold : .semibold))
                            .foregroundStyle(isFocused ? Color.black : Color.white.opacity(0.96))
                            .lineLimit(1)
                        if item.is_live {
                            let newColor = Color(red: 0.16, green: 0.95, blue: 0.68)
                            let badgeColor = item.isNew48h ? newColor : accent
                            Text(item.isNew48h ? "NEW · 今日新采" : "LIVE")
                                .font(.system(size: 16, weight: .bold, design: .monospaced))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(badgeColor.opacity(isFocused ? 0.30 : 0.32), in: Capsule())
                                .foregroundStyle(isFocused ? Color.black : badgeColor)
                        }
                    }
                    Text("\(item.location) · \(item.metric)")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(isFocused ? Color(red: 0.16, green: 0.22, blue: 0.32) : Color.white.opacity(0.64))
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
            }
        }
    }

    private var mysteryBottomBar: some View {
        HStack(spacing: 14) {
            HStack(spacing: 8) {
                Text("NOAA")
                    .font(.system(size: 21, weight: .bold, design: .monospaced))
                    .foregroundStyle(WorldPulsePalette.occultUfo)
                Text(mysterySnapshot.space_weather.badgeText)
                    .font(.system(size: 21, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.92))
            }
            .padding(.leading, 16)

            Divider().frame(height: 22).background(Color.white.opacity(0.18))

            Text(mysterySnapshot.space_weather.alert_summary)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(.white.opacity(0.76))
                .lineLimit(1)

            Spacer(minLength: 10)

            Text("OK 选中 · Play/Pause 巡航 · Menu 返回")
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.58))
                .padding(.trailing, 16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.036, green: 0.018, blue: 0.056).opacity(0.90), in: RoundedRectangle(cornerRadius: 11))
        .overlay(RoundedRectangle(cornerRadius: 11).stroke(WorldPulsePalette.occultLey.opacity(0.28), lineWidth: 1.2))
    }

    // MARK: - ⏳ History Today (Multimodal Bronze Astrolabe Globe)

    private var historyTodayBody: some View {
        ZStack {
            RadialGradient(
                colors: [
                    Color(red: 0.088, green: 0.062, blue: 0.032),
                    Color(red: 0.030, green: 0.022, blue: 0.012),
                    Color(red: 0.009, green: 0.007, blue: 0.004)
                ],
                center: UnitPoint(x: 0.29, y: 0.48),
                startRadius: 90,
                endRadius: 1180
            )
            .ignoresSafeArea()

            VStack(spacing: 9) {
                headerRow1
                    .padding(.horizontal, 24)
                    .padding(.top, 14)

                historyFilterRow
                    .padding(.horizontal, 24)

                HStack(spacing: 16) {
                    ZStack {
                        WorldPulseGlobeScene(
                            points: visibleHistoryEvents.map { $0.asWorldPulsePoint },
                            arcs: historySnapshot.chrono_arcs.map { $0.asWorldPulseArc },
                            cables: [],
                            emphasizeCables: false,
                            selectedID: activeHistoryEvent?.id,
                            yawDeg: historyYawDeg,
                            pitchDeg: historyPitchDeg,
                            focusRevision: historyFocusRevision,
                            isAutoTouring: isAutoTouring,
                            occultTheme: false,
                            chronoTheme: true,
                            solarDate: utcStamp
                        )
                        .clipped()

                        VStack {
                            Spacer()
                            HStack(alignment: .bottom) {
                                historyCornerLegend
                                Spacer()
                                globeBridgeButton(targetLabel: "选入时间轴 →") {
                                    jumpToPrimaryList()
                                }
                                .tvOnMove { dir in
                                    if dir == .right { jumpToPrimaryList() }
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.bottom, 6)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                    .tvFocusSection()

                    historyDossierColumn
                        .frame(width: 740)
                        .frame(maxHeight: .infinity)
                }
                .padding(.horizontal, 24)

                historyBottomBar
                    .frame(height: 46)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 10)
            }

            toastOverlay
        }
    }

    private var historyFilterRow: some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                TenFootPillButton(
                    title: "◀",
                    fontSize: 21,
                    horizontalPadding: 14,
                    verticalPadding: 7,
                    accent: WorldPulsePalette.historyGold,
                    isFocused: focusedTarget == .historyPrev
                ) {
                    shiftHistoryDate(by: -1)
                }
                .focused($focusedTarget, equals: .historyPrev)

                TenFootPillButton(
                    title: "📅 \(historyDate.label)",
                    fontSize: 21,
                    horizontalPadding: 16,
                    verticalPadding: 7,
                    active: historyDate == HistoryDateCursor.today(),
                    accent: WorldPulsePalette.historyGold,
                    isFocused: focusedTarget == .historyToday
                ) {
                    let t = HistoryDateCursor.today()
                    if t != historyDate {
                        historyDate = t
                        historySelectedIndex = 0
                        historyParaIndex = 0
                        showToast("已回到今日 \(t.label)")
                        Task { await loadHistoryToday(date: t, force: false) }
                    } else {
                        showToast("正在刷新 \(t.label) 多模态史料…")
                        Task { await loadHistoryToday(date: t, force: true) }
                    }
                }
                .focused($focusedTarget, equals: .historyToday)

                TenFootPillButton(
                    title: "▶",
                    fontSize: 21,
                    horizontalPadding: 14,
                    verticalPadding: 7,
                    accent: WorldPulsePalette.historyGold,
                    isFocused: focusedTarget == .historyNext
                ) {
                    shiftHistoryDate(by: 1)
                }
                .focused($focusedTarget, equals: .historyNext)
            }

            ForEach(HistoryFilter.allCases) { hf in
                TenFootPillButton(
                    title: hf.rawValue,
                    fontSize: 21,
                    horizontalPadding: 16,
                    verticalPadding: 7,
                    active: historyFilter == hf,
                    accent: WorldPulsePalette.historyGold,
                    isFocused: focusedTarget == .historyFilter(hf)
                ) {
                    historyFilter = hf
                    historySelectedIndex = 0
                    historyParaIndex = 0
                    if let first = visibleHistoryEvents.first {
                        focusHistoryGlobe(on: first)
                    }
                }
                .focused($focusedTarget, equals: .historyFilter(hf))
            }
            Spacer()
        }
        .frame(height: 46)
        .tvFocusSection()
        .tvOnMove { dir in
            if dir == .down {
                if let target = activeHistoryEvent ?? visibleHistoryEvents.first {
                    focusedTarget = .historyRow(target.id)
                } else {
                    focusedTarget = .readerDown
                }
            }
        }
    }

    private var historyCornerLegend: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 14) {
                statDot(color: WorldPulsePalette.historyGold, text: "影像档案")
                statDot(color: WorldPulsePalette.historyIvory, text: "老照片/古画")
                statDot(color: WorldPulsePalette.historyBronze, text: "1900前")
                statDot(color: WorldPulsePalette.historyArc, text: "连线 \(historySnapshot.chrono_arcs.count)")
            }
            Text("\(historySnapshot.date_label) · 史事 \(historySnapshot.counts.total) · 图文 \(historySnapshot.counts.with_image) · 影像 \(historySnapshot.counts.with_video)")
                .font(.system(size: 18, weight: .semibold, design: .monospaced))
                .foregroundStyle(Color(red: 0.96, green: 0.88, blue: 0.74).opacity(0.82))
                .lineLimit(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(red: 0.06, green: 0.04, blue: 0.02).opacity(0.84), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(WorldPulsePalette.historyGold.opacity(0.36), lineWidth: 1.2))
    }

    private var historyDossierColumn: some View {
        VStack(spacing: 10) {
            if let item = activeHistoryEvent {
                historyReaderCard(item)
                    .frame(maxHeight: 570)
                    .layoutPriority(1)
            } else {
                Text("正在加载 \(historyDate.label) 历史档案…")
                    .font(.system(size: 23, weight: .medium))
                    .foregroundStyle(Color(red: 0.94, green: 0.86, blue: 0.72).opacity(0.75))
                    .frame(maxWidth: .infinity, minHeight: 220)
                    .background(Color(red: 0.06, green: 0.04, blue: 0.02).opacity(0.88), in: RoundedRectangle(cornerRadius: 16))
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Rectangle().fill(WorldPulsePalette.historyGold).frame(width: 4, height: 20)
                    Text("编年史料时间轴")
                        .font(.system(size: 21, weight: .bold))
                        .foregroundStyle(Color(red: 0.98, green: 0.90, blue: 0.74))
                    Spacer()
                    Text(historyLoading ? "SYNC…" : "\(historySelectedIndex + 1) / \(max(1, visibleHistoryEvents.count))")
                        .font(.system(size: 20, weight: .bold, design: .monospaced))
                        .foregroundStyle(Color.white.opacity(0.70))
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)

                Divider().background(WorldPulsePalette.historyGold.opacity(0.22))

                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(spacing: 7) {
                            ForEach(Array(visibleHistoryEvents.enumerated()), id: \.element.id) { idx, item in
                                let isActive = (item.id == activeHistoryEvent?.id)
                                let isRowFocused = (focusedTarget == .historyRow(item.id))
                                let accent = WorldPulsePalette.historyColor(for: item)
                                Button {
                                    historySelectedIndex = idx
                                    historyParaIndex = 0
                                    isAutoTouring = false
                                    focusHistoryGlobe(on: item)
                                } label: {
                                    historyListRow(item, isActive: isActive, isFocused: isRowFocused, accent: accent)
                                }
                                .buttonStyle(.plain)
                                .focused($focusedTarget, equals: .historyRow(item.id))
                                .id(item.id)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                    }
                    .onChange(of: activeHistoryEvent?.id) { newID in
                        if let newID {
                            withAnimation(.easeInOut(duration: 0.22)) { proxy.scrollTo(newID, anchor: .center) }
                        }
                    }
                    .onChange(of: focusedTarget) { target in
                        if case let .historyRow(id) = target {
                            withAnimation(.easeInOut(duration: 0.18)) { proxy.scrollTo(id, anchor: .center) }
                        }
                    }
                }
                .tvFocusSection()
                .tvOnMove { dir in
                    if dir == .left {
                        focusedTarget = .globeBridge
                    } else if dir == .up,
                              case let .historyRow(fid) = focusedTarget,
                              fid == visibleHistoryEvents.first?.id {
                        focusedTarget = .readerDown
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(Color(red: 0.055, green: 0.038, blue: 0.020).opacity(0.88), in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(WorldPulsePalette.historyGold.opacity(0.32), lineWidth: 1.2))
        }
    }

    private func historyReaderCard(_ item: HistoryEventItem) -> some View {
        let accent = WorldPulsePalette.historyColor(for: item)
        let paras = item.storyParagraphs
        let videoURL = item.resolvedVideoURL(edgeBaseURL: edgeBaseURL)
        let imageURL = item.resolvedImageURL(edgeBaseURL: edgeBaseURL)

        return VStack(alignment: .leading, spacing: 6) {
            if videoURL != nil || imageURL != nil {
                ZStack(alignment: .topLeading) {
                    if let videoURL {
                        InlineHistoricalFilmView(
                            url: videoURL,
                            isMuted: historyAudioMuted,
                            fallbackImageURL: imageURL,
                            caption: item.subject_title,
                            fallbackEmoji: item.country_flag,
                            accent: accent
                        )
                    } else {
                        KenBurnsHistoricalPhotoView(
                            url: imageURL,
                            caption: "\(item.year_label) · \(item.subject_title)",
                            fallbackEmoji: item.country_flag,
                            accent: accent
                        )
                    }

                    HStack {
                        Text(videoURL != nil ? "🎬 历史影像 · LOOP" : "🖼️ 馆藏照片/古画")
                            .font(.system(size: 18, weight: .bold))
                            .foregroundStyle(Color.white)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 2)
                            .background(
                                (videoURL != nil ? Color(red: 0.68, green: 0.16, blue: 0.12) : Color.black).opacity(0.76),
                                in: Capsule()
                            )
                        Spacer()
                    }
                    .padding(10)
                }
                .frame(height: 172)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(accent.opacity(0.45), lineWidth: 1.2))
            }

            HStack(spacing: 10) {
                Text(item.year_label)
                    .font(.system(size: 20, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 2)
                    .background(accent.opacity(0.24), in: Capsule())
                    .foregroundStyle(accent)
                Text("\(item.country_flag) \(item.location_zh)")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(Color(red: 0.98, green: 0.90, blue: 0.78))
                    .lineLimit(1)
                Spacer()
                Text("距今 \(item.years_ago) 年")
                    .font(.system(size: 19, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.68))
            }

            Text(item.title)
                .font(.system(size: 32, weight: .bold))
                .foregroundStyle(.white)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            ScrollViewReader { readerProxy in
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(paras.enumerated()), id: \.offset) { pIdx, pText in
                            Text(pText)
                                .font(.system(size: 25, weight: .regular))
                                .lineSpacing(5)
                                .fixedSize(horizontal: false, vertical: true)
                                .foregroundStyle(Color(red: 0.953, green: 0.965, blue: 0.980))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id("hpara-\(pIdx)")
                        }
                    }
                    .padding(.trailing, 8)
                    .padding(.bottom, 18)
                }
                .frame(minHeight: 206, maxHeight: imageURL == nil && videoURL == nil ? .infinity : 206, alignment: .top)
                .onChange(of: item.id) { _ in
                    historyParaIndex = 0
                    readerProxy.scrollTo("hpara-0", anchor: .top)
                }
                .onChange(of: historyParaIndex) { idx in
                    withAnimation(.easeInOut(duration: 0.26)) {
                        readerProxy.scrollTo("hpara-\(min(idx, max(0, paras.count - 1)))", anchor: .top)
                    }
                }
            }

            HStack(spacing: 9) {
                TenFootPillButton(
                    title: "📖 下翻",
                    fontSize: 21,
                    horizontalPadding: 13,
                    verticalPadding: 5,
                    accent: WorldPulsePalette.historyGold,
                    isFocused: focusedTarget == .readerDown
                ) {
                    isAutoTouring = false
                    historyParaIndex = (historyParaIndex < max(0, paras.count - 1)) ? (historyParaIndex + 1) : 0
                }
                .focused($focusedTarget, equals: .readerDown)

                TenFootPillButton(
                    title: "⬆️ 上翻",
                    fontSize: 21,
                    horizontalPadding: 13,
                    verticalPadding: 5,
                    accent: WorldPulsePalette.historyGold,
                    isFocused: focusedTarget == .readerUp
                ) {
                    isAutoTouring = false
                    historyParaIndex = max(0, historyParaIndex - 1)
                }
                .focused($focusedTarget, equals: .readerUp)

                if videoURL != nil {
                    TenFootPillButton(
                        title: historyAudioMuted ? "🔊 原声" : "🔇 静音",
                        fontSize: 21,
                        horizontalPadding: 13,
                        verticalPadding: 5,
                        active: !historyAudioMuted,
                        accent: WorldPulsePalette.historyGold,
                        isFocused: focusedTarget == .readerAudio
                    ) {
                        historyAudioMuted.toggle()
                    }
                    .focused($focusedTarget, equals: .readerAudio)
                }

                TenFootPillButton(
                    title: "⏫ 卷首",
                    fontSize: 21,
                    horizontalPadding: 13,
                    verticalPadding: 5,
                    accent: WorldPulsePalette.historyGold,
                    isFocused: focusedTarget == .readerTop
                ) {
                    isAutoTouring = false
                    historyParaIndex = 0
                }
                .focused($focusedTarget, equals: .readerTop)

                Spacer()

                TenFootPillButton(
                    title: "下一条 →",
                    fontSize: 21,
                    horizontalPadding: 13,
                    verticalPadding: 5,
                    prominent: true,
                    accent: WorldPulsePalette.historyGold,
                    isFocused: focusedTarget == .readerNext
                ) {
                    let items = visibleHistoryEvents
                    guard !items.isEmpty else { return }
                    historySelectedIndex = (historySelectedIndex + 1) % items.count
                    historyParaIndex = 0
                    focusHistoryGlobe(on: items[historySelectedIndex])
                }
                .focused($focusedTarget, equals: .readerNext)
            }
            .tvFocusSection()
            .tvOnMove { dir in
                if dir == .down, let target = activeHistoryEvent ?? visibleHistoryEvents.first {
                    focusedTarget = .historyRow(target.id)
                } else if dir == .left && focusedTarget == .readerDown {
                    focusedTarget = .globeBridge
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color(red: 0.068, green: 0.046, blue: 0.024).opacity(0.92), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(accent.opacity(0.48), lineWidth: 1.4))
    }

    private func historyListRow(_ item: HistoryEventItem, isActive: Bool, isFocused: Bool, accent: Color) -> some View {
        let badge = item.video_url != nil ? "🎬" : (item.image_url != nil ? "🖼️" : "📜")
        return TenFootRowShell(isActive: isActive, isFocused: isFocused, accent: accent) {
            HStack(spacing: 10) {
                Text(badge).font(.system(size: 20))
                Text(item.year_label.replacingOccurrences(of: " 年", with: ""))
                    .font(.system(size: 18, weight: .bold, design: .monospaced))
                    .foregroundStyle(isFocused ? Color.black : accent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(accent.opacity(isFocused ? 0.30 : 0.20), in: RoundedRectangle(cornerRadius: 6))
                    .frame(minWidth: 82)
                Text(item.country_flag).font(.system(size: 22))
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title)
                        .font(.system(size: 23, weight: (isActive || isFocused) ? .bold : .semibold))
                        .foregroundStyle(isFocused ? Color.black : Color.white.opacity(0.96))
                        .lineLimit(1)
                    Text(item.location_zh)
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(isFocused ? Color(red: 0.16, green: 0.20, blue: 0.26) : Color.white.opacity(0.64))
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
            }
        }
    }

    private var historyBottomBar: some View {
        HStack(spacing: 14) {
            HStack(spacing: 8) {
                Text("CHRONO")
                    .font(.system(size: 21, weight: .bold, design: .monospaced))
                    .foregroundStyle(WorldPulsePalette.historyGold)
                Text("\(historySnapshot.date_label) · 史事 \(historySnapshot.counts.total) · 图文 \(historySnapshot.counts.with_image) · 影像 \(historySnapshot.counts.with_video)")
                    .font(.system(size: 21, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.92))
            }
            .padding(.leading, 16)

            Divider().frame(height: 22).background(WorldPulsePalette.historyGold.opacity(0.28))

            Text("东亚 \(historySnapshot.counts.east_asia) · 古史 \(historySnapshot.counts.ancient) · 艺文 \(historySnapshot.counts.culture_sci) · 近现代 \(historySnapshot.counts.modern)")
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(Color(red: 0.96, green: 0.88, blue: 0.74).opacity(0.84))
                .lineLimit(1)

            Spacer(minLength: 8)

            Text("OK 选中 · Play/Pause 巡航")
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.58))
                .padding(.trailing, 16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.052, green: 0.036, blue: 0.018).opacity(0.90), in: RoundedRectangle(cornerRadius: 11))
        .overlay(RoundedRectangle(cornerRadius: 11).stroke(WorldPulsePalette.historyGold.opacity(0.30), lineWidth: 1.2))
    }

    // MARK: - Shared Corner & Ticker Elements

    private func globeBridgeButton(targetLabel: String, action: @escaping () -> Void) -> some View {
        TenFootPillButton(
            title: "🎯 \(targetLabel)",
            fontSize: 20,
            horizontalPadding: 16,
            verticalPadding: 8,
            active: false,
            accent: currentPillarAccent,
            isFocused: focusedTarget == .globeBridge,
            action: action
        )
        .focused($focusedTarget, equals: .globeBridge)
    }

    private var toastOverlay: some View {
        Group {
            if let toastText {
                VStack {
                    Spacer()
                    Text(toastText)
                        .font(.system(size: 22, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 28)
                        .padding(.vertical, 12)
                        .background(Color(red: 0.04, green: 0.06, blue: 0.12).opacity(0.94), in: Capsule())
                        .overlay(Capsule().stroke(Color(red: 0.28, green: 0.84, blue: 1.0).opacity(0.55), lineWidth: 1.4))
                        .padding(.bottom, 64)
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
    }

    private var globeCornerReadout: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 14) {
                statDot(color: WorldPulsePalette.market, text: "金融 \(snapshot.counts.market)")
                statDot(color: WorldPulsePalette.aviation, text: "航空 \(snapshot.counts.aviation)")
                statDot(color: WorldPulsePalette.quake, text: "地震 \(snapshot.counts.natural)")
                statDot(color: WorldPulsePalette.chokepoint, text: "海峡 \(snapshot.counts.infra)")
            }
            Text("飞线 \(visibleArcs.count) · 光缆 \(snapshot.cables.count) · \(subsolarLabel)")
                .font(.system(size: 18, weight: .semibold, design: .monospaced))
                .foregroundStyle(Color.white.opacity(0.72))
                .lineLimit(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(Color(red: 0.03, green: 0.05, blue: 0.09).opacity(0.84), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(red: 0.24, green: 0.56, blue: 0.78).opacity(0.32), lineWidth: 1.2))
    }

    private func statDot(color: Color, text: String) -> some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 9, height: 9)
            Text(text)
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(.white.opacity(0.92))
        }
    }

    private var marketTickerBar: some View {
        HStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("行情")
                    .font(.system(size: 21, weight: .bold))
                    .foregroundStyle(Color(red: 1.0, green: 0.78, blue: 0.28))
                Text(snapshot.macro_verdict)
                    .font(.system(size: 20, weight: .bold, design: .monospaced))
                    .foregroundStyle(verdictColor)
            }
            .padding(.horizontal, 16)

            Divider().frame(height: 22).background(Color.white.opacity(0.20))

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 24) {
                    ForEach(snapshot.markets.prefix(14)) { m in
                        HStack(spacing: 8) {
                            Text(m.symbol)
                                .font(.system(size: 21, weight: .bold, design: .monospaced))
                                .foregroundStyle(.white)
                            Text(m.formattedPrice)
                                .font(.system(size: 21, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.88))
                            Text(m.formattedChange)
                                .font(.system(size: 21, weight: .bold, design: .monospaced))
                                .foregroundStyle(m.change >= 0 ? Color(red: 0.26, green: 0.92, blue: 0.58) : Color(red: 1.0, green: 0.44, blue: 0.36))
                        }
                    }
                    if snapshot.markets.isEmpty {
                        Text("OK 选中新闻/海峡/地震锁定地球 · Play/Pause 巡航 · Menu 返回")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.68))
                    }
                }
                .padding(.horizontal, 18)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.028, green: 0.044, blue: 0.075).opacity(0.90), in: RoundedRectangle(cornerRadius: 11))
        .overlay(RoundedRectangle(cornerRadius: 11).stroke(Color.white.opacity(0.14), lineWidth: 1.2))
    }

    private var verdictColor: Color {
        switch snapshot.macro_verdict {
        case "BULLISH": return Color(red: 0.26, green: 0.90, blue: 0.56)
        case "CAUTIOUS": return Color(red: 1.0, green: 0.42, blue: 0.36)
        default: return Color.white.opacity(0.68)
        }
    }

    // MARK: - Actions & Networking

    private func clearManualSelection() {
        selectedNewsID = nil
        selectedChokepointID = nil
        selectedQuakeID = nil
    }

    private func showToast(_ text: String) {
        withAnimation(.easeIn(duration: 0.18)) {
            toastText = text
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if toastText == text {
                withAnimation(.easeOut(duration: 0.25)) {
                    toastText = nil
                }
            }
        }
    }

    private func prioritizedTourPoints() -> [WorldPulsePoint] {
        let pts = visiblePoints
        let high = pts.filter { $0.severity == "high" || $0.isChokepoint || ($0.magnitude ?? 0) >= 5.2 }
        return high.isEmpty ? pts : high
    }

    private func focusGlobe(lat: Double, lon: Double) {
        let angles = WorldPulseMath.cameraFocusAngles(latDeg: lat, lonDeg: lon)
        pitchDeg = angles.pitchX * 180.0 / Double.pi
        yawDeg = angles.yawY * 180.0 / Double.pi
        focusRevision += 1
    }

    private func focusMysteryGlobe(on item: MysteryDossierItem) {
        let angles = WorldPulseMath.cameraFocusAngles(latDeg: item.lat, lonDeg: item.lon)
        mysteryPitchDeg = angles.pitchX * 180.0 / Double.pi
        mysteryYawDeg = angles.yawY * 180.0 / Double.pi
        mysteryFocusRevision += 1
    }

    private func focusHistoryGlobe(on item: HistoryEventItem) {
        let angles = WorldPulseMath.cameraFocusAngles(latDeg: item.lat, lonDeg: item.lon)
        historyPitchDeg = angles.pitchX * 180.0 / Double.pi
        historyYawDeg = angles.yawY * 180.0 / Double.pi
        historyFocusRevision += 1
    }

    private func shiftHistoryDate(by delta: Int) {
        let next = historyDate.shifted(byDays: delta)
        historyDate = next
        historySelectedIndex = 0
        historyParaIndex = 0
        historyLoading = true
        showToast("正在翻阅 \(next.label) 历史档案…")
        Task { await loadHistoryToday(date: next, force: false) }
    }

    @MainActor
    @discardableResult
    private func checkNaturalDayRollover() -> Bool {
        let nowToday = HistoryDateCursor.today()
        let todayYMD = HistoryDateCursor.todayYMD()
        var rolled = false
        if nowToday != lastAutoToday {
            if historyDate == lastAutoToday {
                historyDate = nowToday
            }
            lastAutoToday = nowToday
            rolled = true
        }
        let historyLagged = (historyDate == nowToday && !historySnapshot.stale && (historySnapshot.month != nowToday.month || historySnapshot.day != nowToday.day))
        let mysteryLagged = (!mysterySnapshot.stale && mysterySnapshot.rotation_date != nil && mysterySnapshot.rotation_date != todayYMD)
        if rolled || historyLagged || mysteryLagged {
            Task {
                async let p: Void = loadPulse(force: true)
                async let m: Void = loadMysteryAtlas(force: true)
                async let h: Void = loadHistoryToday(date: historyDate, force: true)
                _ = await (p, m, h)
            }
            return true
        }
        return false
    }

    @MainActor
    private func loadHistoryToday(date: HistoryDateCursor, force: Bool) async {
        var comps = URLComponents(url: edgeBaseURL.appendingPathComponent("api/v2/history-today"), resolvingAgainstBaseURL: false)
        var items = [
            URLQueryItem(name: "month", value: String(date.month)),
            URLQueryItem(name: "day", value: String(date.day))
        ]
        if force {
            items.append(URLQueryItem(name: "force", value: "1"))
            items.append(URLQueryItem(name: "refresh", value: "1"))
        }
        comps?.queryItems = items
        guard let url = comps?.url else {
            historyLoading = false
            return
        }
        var req = URLRequest(url: url, timeoutInterval: force ? 35 : 18)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode == 200 {
                let parsed = HistoryTodayParser.decode(data: data)
                if date == historyDate {
                    historySnapshot = parsed
                    if historySelectedIndex >= visibleHistoryEvents.count { historySelectedIndex = 0 }
                    if let first = visibleHistoryEvents.first {
                        focusHistoryGlobe(on: first)
                    }
                    if force {
                        showToast("已刷新 \(parsed.date_label)：史事 \(parsed.counts.total) · 影像 \(parsed.counts.with_video)")
                    }
                }
            }
        } catch {
            if force { showToast("历史同日刷新超时，保留本地缓存") }
        }
        if date == historyDate {
            historyLoading = false
        }
    }

    @MainActor
    private func loadPulse(force: Bool) async {
        if force { isRefreshing = true }
        var comps = URLComponents(url: edgeBaseURL.appendingPathComponent("api/v2/world-pulse"), resolvingAgainstBaseURL: false)
        if force {
            comps?.queryItems = [
                URLQueryItem(name: "force", value: "1"),
                URLQueryItem(name: "refresh", value: "1")
            ]
        }
        guard let url = comps?.url else {
            isLoading = false
            isRefreshing = false
            return
        }
        var req = URLRequest(url: url, timeoutInterval: force ? 25 : 10)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode == 200 {
                let parsed = WorldPulseParser.decode(data: data)
                snapshot = parsed
                if selectedIndex >= visiblePoints.count { selectedIndex = 0 }
                if isLoading, let first = prioritizedTourPoints().first ?? visiblePoints.first {
                    if let idx = visiblePoints.firstIndex(where: { $0.id == first.id }) {
                        selectedIndex = idx
                    }
                    focusGlobe(lat: first.lat, lon: first.lon)
                }
                if force {
                    showToast("已刷新：新闻 \(parsed.live_news.count) 条 · 行情 \(parsed.markets.count) 项")
                }
            }
        } catch {
            if force { showToast("刷新超时，保留上一轮本地快照") }
        }
        isLoading = false
        isRefreshing = false
    }

    @MainActor
    private func loadMysteryAtlas(force: Bool) async {
        var comps = URLComponents(url: edgeBaseURL.appendingPathComponent("api/v2/mystery-atlas"), resolvingAgainstBaseURL: false)
        if force {
            comps?.queryItems = [
                URLQueryItem(name: "force", value: "1"),
                URLQueryItem(name: "refresh", value: "1")
            ]
        }
        guard let url = comps?.url else {
            mysteryLoading = false
            return
        }
        var req = URLRequest(url: url, timeoutInterval: force ? 25 : 12)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode == 200 {
                let parsed = MysteryAtlasParser.decode(data: data)
                mysterySnapshot = parsed
                if mysterySelectedIndex >= visibleMysteryItems.count { mysterySelectedIndex = 0 }
                if mysteryLoading, let first = visibleMysteryItems.first {
                    focusMysteryGlobe(on: first)
                }
                if force {
                    showToast("已刷新：卷宗 \(parsed.dossiers.count) · 实时异象 \(parsed.counts.live_items)")
                }
            }
        } catch {
            if force { showToast("怪谈刷新超时，保留本地缓存") }
        }
        mysteryLoading = false
    }
}

// MARK: - 10-Foot Deterministic Focus Controls (White Cursor vs Colored Active)

private struct TenFootPillLabel: View {
    let title: String
    let fontSize: CGFloat
    let horizontalPadding: CGFloat
    let verticalPadding: CGFloat
    let prominent: Bool
    let active: Bool
    let accent: Color
    let externalFocused: Bool
    let expandWidth: Bool
    @Environment(\.isFocused) private var envFocused

    var body: some View {
        let focused: Bool = externalFocused || envFocused
        let textWeight: Font.Weight = (active || prominent || focused) ? .bold : .semibold
        let fgColor: Color = focused ? Color.black : Color.white.opacity((active || prominent) ? 0.99 : 0.88)
        let bgColor: Color = {
            if focused { return Color.white }
            if active { return accent.opacity(0.44) }
            if prominent { return Color.white.opacity(0.20) }
            return Color.white.opacity(0.10)
        }()
        let strokeColor: Color = {
            if focused { return accent }
            if active { return accent.opacity(0.95) }
            return Color.white.opacity(0.18)
        }()
        let strokeWidth: CGFloat = focused ? 3.2 : (active ? 2.0 : 1.0)
        let shadowColor: Color = focused ? accent.opacity(0.55) : Color.clear
        let scaleVal: CGFloat = focused ? 1.04 : 1.0
        let maxW: CGFloat? = expandWidth ? .infinity : nil

        return Text(title)
            .font(.system(size: fontSize, weight: textWeight))
            .foregroundStyle(fgColor)
            .lineLimit(1)
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .frame(maxWidth: maxW)
            .background(bgColor, in: Capsule())
            .overlay(Capsule().stroke(strokeColor, lineWidth: strokeWidth))
            .scaleEffect(scaleVal)
            .shadow(color: shadowColor, radius: 12, y: 2)
            .animation(.easeOut(duration: 0.12), value: focused)
    }
}

private struct TenFootPillButton: View {
    let title: String
    var fontSize: CGFloat = 21
    var horizontalPadding: CGFloat = 16
    var verticalPadding: CGFloat = 8
    var prominent: Bool = false
    var active: Bool = false
    var accent: Color = Color(red: 0.34, green: 0.68, blue: 1.0)
    var isFocused: Bool = false
    var expandWidth: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            TenFootPillLabel(
                title: title,
                fontSize: fontSize,
                horizontalPadding: horizontalPadding,
                verticalPadding: verticalPadding,
                prominent: prominent,
                active: active,
                accent: accent,
                externalFocused: isFocused,
                expandWidth: expandWidth
            )
        }
        .buttonStyle(.plain)
    }
}

private struct TenFootRowShell<Content: View>: View {
    let isActive: Bool
    let isFocused: Bool
    let accent: Color
    @ViewBuilder let content: () -> Content
    @Environment(\.isFocused) private var envFocused

    var body: some View {
        let focused: Bool = isFocused || envFocused
        let barColor: Color = (focused || isActive) ? accent : Color.clear
        let barWidth: CGFloat = focused ? 8 : (isActive ? 6 : 0)
        let bgColor: Color = {
            if focused { return Color(red: 0.96, green: 0.98, blue: 1.0) }
            if isActive { return accent.opacity(0.24) }
            return Color.white.opacity(0.055)
        }()
        let strokeColor: Color = {
            if focused { return accent }
            if isActive { return accent.opacity(0.82) }
            return Color.white.opacity(0.08)
        }()
        let strokeWidth: CGFloat = focused ? 3.8 : (isActive ? 2.0 : 1.0)
        let shadowColor: Color = focused ? accent.opacity(0.50) : Color.clear
        let scaleVal: CGFloat = focused ? 1.02 : 1.0

        return HStack(spacing: 0) {
            RoundedRectangle(cornerRadius: 3)
                .fill(barColor)
                .frame(width: barWidth)
                .padding(.vertical, 5)
            content()
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(bgColor, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(strokeColor, lineWidth: strokeWidth))
        .scaleEffect(scaleVal)
        .shadow(color: shadowColor, radius: 14, y: 3)
        .animation(.easeOut(duration: 0.12), value: focused)
    }
}

private enum WorldPulsePalette {
    static let market = Color(red: 1.0, green: 0.78, blue: 0.28)
    static let aviation = Color(red: 0.24, green: 0.84, blue: 1.0)
    static let quake = Color(red: 1.0, green: 0.36, blue: 0.28)
    static let chokepoint = Color(red: 0.96, green: 0.62, blue: 0.18)
    static let infra = Color(red: 0.72, green: 0.44, blue: 1.0)

    static let occultGhost = Color(red: 0.96, green: 0.32, blue: 0.24)
    static let occultUfo = Color(red: 0.12, green: 0.91, blue: 0.62)
    static let occultFireball = Color(red: 1.0, green: 0.50, blue: 0.14)
    static let occultLey = Color(red: 0.72, green: 0.46, blue: 0.96)

    static let historyGold = Color(red: 0.95, green: 0.74, blue: 0.30)
    static let historyBronze = Color(red: 0.82, green: 0.50, blue: 0.24)
    static let historyIvory = Color(red: 0.96, green: 0.90, blue: 0.76)
    static let historyArc = Color(red: 0.88, green: 0.68, blue: 0.36)

    static func historyColor(for item: HistoryEventItem) -> Color {
        if item.video_url != nil { return historyGold }
        if item.category == "ancient" { return historyBronze }
        return historyIvory
    }

    static func newsCategoryColor(_ category: String) -> Color {
        switch category {
        case "geopolitics": return Color(red: 1.0, green: 0.42, blue: 0.32)
        case "finance": return market
        case "tech": return Color(red: 0.24, green: 0.86, blue: 1.0)
        default: return Color(red: 0.46, green: 0.86, blue: 0.78)
        }
    }

    static func chokepointStatusColor(_ status: String) -> Color {
        switch status.lowercased() {
        case "red": return Color(red: 1.0, green: 0.32, blue: 0.26)
        case "amber", "yellow", "orange": return chokepoint
        default: return Color(red: 0.22, green: 0.88, blue: 0.58)
        }
    }

    static func quakeColor(severity: String) -> Color {
        switch severity {
        case "high": return Color(red: 1.0, green: 0.28, blue: 0.24)
        case "medium": return Color(red: 1.0, green: 0.58, blue: 0.22)
        default: return Color(red: 0.98, green: 0.78, blue: 0.32)
        }
    }

    static func color(for pt: WorldPulsePoint) -> Color {
        if pt.subkind == "ghost" { return occultGhost }
        if pt.subkind == "ufo" { return occultUfo }
        if pt.subkind == "fireball" { return occultFireball }
        if pt.subkind == "history_video" { return historyGold }
        if pt.subkind == "history_ancient" { return historyBronze }
        if pt.subkind == "history_image" { return historyIvory }
        if pt.subkind == "news" { return Color(red: 0.30, green: 0.92, blue: 1.0) }
        if pt.isChokepoint {
            return pt.severity == "high" ? Color(red: 1.0, green: 0.32, blue: 0.26) : chokepoint
        }
        switch pt.category {
        case "market": return market
        case "natural": return quake
        case "infra": return infra
        default: return aviation
        }
    }

    static func mysteryColor(for item: MysteryDossierItem) -> Color {
        switch item.beacon_kind {
        case "ufo": return occultUfo
        case "fireball": return occultFireball
        default: return occultGhost
        }
    }

    static func uiColor(for pt: WorldPulsePoint) -> UIColor {
        if pt.subkind == "ghost" { return UIColor(red: 0.96, green: 0.32, blue: 0.24, alpha: 1.0) }
        if pt.subkind == "ufo" { return UIColor(red: 0.12, green: 0.91, blue: 0.62, alpha: 1.0) }
        if pt.subkind == "fireball" { return UIColor(red: 1.0, green: 0.50, blue: 0.14, alpha: 1.0) }
        if pt.subkind == "history_video" { return UIColor(red: 0.98, green: 0.78, blue: 0.30, alpha: 1.0) }
        if pt.subkind == "history_ancient" { return UIColor(red: 0.86, green: 0.52, blue: 0.24, alpha: 1.0) }
        if pt.subkind == "history_image" { return UIColor(red: 0.96, green: 0.90, blue: 0.76, alpha: 1.0) }
        if pt.subkind == "news" { return UIColor(red: 0.30, green: 0.92, blue: 1.0, alpha: 1.0) }
        if pt.isChokepoint {
            return pt.severity == "high"
                ? UIColor(red: 1.0, green: 0.30, blue: 0.24, alpha: 1.0)
                : UIColor(red: 0.96, green: 0.62, blue: 0.18, alpha: 1.0)
        }
        switch pt.category {
        case "market": return UIColor(red: 1.0, green: 0.78, blue: 0.28, alpha: 1.0)
        case "natural": return UIColor(red: 1.0, green: 0.36, blue: 0.28, alpha: 1.0)
        case "infra": return UIColor(red: 0.72, green: 0.44, blue: 1.0, alpha: 1.0)
        default: return UIColor(red: 0.24, green: 0.84, blue: 1.0, alpha: 1.0)
        }
    }
}

// MARK: - Multimodal Historical Photo (Ken Burns) & Inline Archival Film Player

private final class HistoricalImageCache {
    static let shared = NSCache<NSURL, UIImage>()
}

private struct KenBurnsHistoricalPhotoView: View {
    let url: URL?
    let caption: String
    let fallbackEmoji: String
    let accent: Color

    @State private var loadedImage: UIImage? = nil
    @State private var isZoomed: Bool = false

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            if let img = loadedImage {
                GeometryReader { geo in
                    Image(uiImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .scaleEffect(isZoomed ? 1.08 : 1.00)
                        .offset(x: isZoomed ? -6 : 6, y: isZoomed ? -4 : 4)
                        .animation(.easeInOut(duration: 14.0).repeatForever(autoreverses: true), value: isZoomed)
                        .clipped()
                }
                .onAppear { isZoomed = true }
            } else {
                LinearGradient(
                    colors: [accent.opacity(0.24), Color(red: 0.06, green: 0.04, blue: 0.02)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                VStack(spacing: 8) {
                    Text(fallbackEmoji).font(.system(size: 40))
                    Text(url == nil ? "文字卷宗存档" : "正在缓存档案影像…")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.78))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            LinearGradient(
                colors: [.clear, Color.black.opacity(0.32), Color.black.opacity(0.84)],
                startPoint: .center,
                endPoint: .bottom
            )

            Text(caption)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(1)
                .padding(.horizontal, 14)
                .padding(.bottom, 8)
        }
        .background(Color(red: 0.05, green: 0.035, blue: 0.02))
        .task(id: url) {
            await fetchImage()
        }
    }

    @MainActor
    private func fetchImage() async {
        guard let url else {
            loadedImage = nil
            return
        }
        if let hit = HistoricalImageCache.shared.object(forKey: url as NSURL) {
            loadedImage = hit
            return
        }
        loadedImage = nil
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.cachePolicy = .returnCacheDataElseLoad
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode == 200,
               let img = UIImage(data: data) {
                HistoricalImageCache.shared.setObject(img, forKey: url as NSURL)
                loadedImage = img
            }
        } catch {
            // Keep graceful emblem fallback
        }
    }
}

private final class ArchivalFilmContainerView: UIView {
    private static let sharedCIContext = CIContext()
    let playerLayer = AVPlayerLayer()
    var currentURL: URL?
    var queuePlayer: AVQueuePlayer?
    var looper: AVPlayerLooper?
    var videoOutput: AVPlayerItemVideoOutput?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(red: 0.04, green: 0.03, blue: 0.02, alpha: 1.0)
        playerLayer.videoGravity = .resizeAspectFill
        layer.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        playerLayer.frame = bounds
    }

    func load(url: URL, isMuted: Bool) {
        if currentURL == url, let qp = queuePlayer {
            qp.isMuted = isMuted
            return
        }
        teardown()
        currentURL = url
        let asset = AVURLAsset(url: url)
        let item = AVPlayerItem(asset: asset)
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)
        ]
        let out = AVPlayerItemVideoOutput(pixelBufferAttributes: attrs)
        item.add(out)
        let qp = AVQueuePlayer(items: [])
        qp.isMuted = isMuted
        qp.preventsDisplaySleepDuringVideoPlayback = false
        let lp = AVPlayerLooper(player: qp, templateItem: item)
        playerLayer.player = qp
        queuePlayer = qp
        looper = lp
        videoOutput = out
        qp.play()
    }

    func snapshotCurrentVideoFrame() -> UIImage? {
        guard let qp = queuePlayer, let currentItem = qp.currentItem else { return nil }
        let out: AVPlayerItemVideoOutput
        if let existing = currentItem.outputs.compactMap({ $0 as? AVPlayerItemVideoOutput }).first {
            out = existing
        } else {
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)
            ]
            let newOut = AVPlayerItemVideoOutput(pixelBufferAttributes: attrs)
            currentItem.add(newOut)
            videoOutput = newOut
            out = newOut
        }
        let t = currentItem.currentTime()
        guard t.isValid, let pb = out.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: nil) else {
            return nil
        }
        let ciImg = CIImage(cvPixelBuffer: pb)
        guard let cgImg = Self.sharedCIContext.createCGImage(ciImg, from: ciImg.extent) else {
            return nil
        }
        return UIImage(cgImage: cgImg)
    }

    func teardown() {
        looper?.disableLooping()
        looper = nil
        videoOutput = nil
        queuePlayer?.pause()
        queuePlayer?.replaceCurrentItem(with: nil)
        queuePlayer = nil
        playerLayer.player = nil
        currentURL = nil
    }
}

private struct InlineHistoricalFilmView: UIViewRepresentable {
    let url: URL
    let isMuted: Bool
    let fallbackImageURL: URL?
    let caption: String
    let fallbackEmoji: String
    let accent: Color

    func makeUIView(context: Context) -> ArchivalFilmContainerView {
        let v = ArchivalFilmContainerView()
        v.load(url: url, isMuted: isMuted)
        return v
    }

    func updateUIView(_ uiView: ArchivalFilmContainerView, context: Context) {
        uiView.load(url: url, isMuted: isMuted)
    }

    static func dismantleUIView(_ uiView: ArchivalFilmContainerView, coordinator: ()) {
        uiView.teardown()
    }
}

// MARK: - Pure Matte 4K Dark-Night Tactical 3D Globe (Zero Glare)

private struct WorldPulseGlobeScene: UIViewRepresentable {
    let points: [WorldPulsePoint]
    let arcs: [WorldPulseArc]
    let cables: [WorldPulseCable]
    let emphasizeCables: Bool
    let selectedID: String?
    let yawDeg: Double
    let pitchDeg: Double
    let focusRevision: Int
    let isAutoTouring: Bool
    let occultTheme: Bool
    var chronoTheme: Bool = false
    let solarDate: Date

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView(frame: .zero)
        view.backgroundColor = .clear
        view.antialiasingMode = .multisampling4X
        view.isUserInteractionEnabled = false
        view.preferredFramesPerSecond = 60
        view.loops = true
        view.isPlaying = true

        let scene = SCNScene()
        view.scene = scene

        let camNode = SCNNode()
        camNode.camera = SCNCamera()
        camNode.camera?.fieldOfView = 27.5
        camNode.camera?.zNear = 0.2
        camNode.camera?.zFar = 40.0
        camNode.position = SCNVector3(0, 0, 5.05)
        scene.rootNode.addChildNode(camNode)

        scene.rootNode.addChildNode(Coordinator.makeStarfieldNode(count: 460, occult: occultTheme))

        let globeRoot = SCNNode()
        globeRoot.eulerAngles = SCNVector3(Float(pitchDeg * .pi / 180.0), Float(yawDeg * .pi / 180.0), 0)
        scene.rootNode.addChildNode(globeRoot)
        context.coordinator.globeRoot = globeRoot

        let spinNode = SCNNode()
        globeRoot.addChildNode(spinNode)
        context.coordinator.spinNode = spinNode

        let sunNode = SCNNode()
        sunNode.light = SCNLight()
        sunNode.light?.type = .directional
        sunNode.light?.intensity = occultTheme ? 520 : (chronoTheme ? 690 : 740)
        sunNode.light?.color = occultTheme
            ? UIColor(red: 0.72, green: 0.60, blue: 0.88, alpha: 1.0)
            : (chronoTheme
                ? UIColor(red: 1.0, green: 0.88, blue: 0.66, alpha: 1.0)
                : UIColor(red: 0.90, green: 0.95, blue: 1.0, alpha: 1.0))
        let sv = WorldPulseMath.subsolarVector(at: solarDate, radius: 10.0)
        sunNode.position = SCNVector3(Float(sv.x), Float(sv.y), Float(sv.z))
        sunNode.look(at: SCNVector3(0, 0, 0))
        spinNode.addChildNode(sunNode)
        context.coordinator.sunNode = sunNode

        let ambient = SCNNode()
        ambient.light = SCNLight()
        ambient.light?.type = .ambient
        ambient.light?.intensity = occultTheme ? 520 : (chronoTheme ? 540 : 480)
        ambient.light?.color = occultTheme
            ? UIColor(red: 0.36, green: 0.42, blue: 0.64, alpha: 1.0)
            : (chronoTheme
                ? UIColor(red: 0.64, green: 0.50, blue: 0.32, alpha: 1.0)
                : UIColor(red: 0.48, green: 0.62, blue: 0.78, alpha: 1.0))
        scene.rootNode.addChildNode(ambient)

        let fill = SCNNode()
        fill.light = SCNLight()
        fill.light?.type = .directional
        fill.light?.intensity = occultTheme ? 180 : (chronoTheme ? 220 : 210)
        fill.light?.color = occultTheme
            ? UIColor(red: 0.56, green: 0.24, blue: 0.44, alpha: 1.0)
            : (chronoTheme
                ? UIColor(red: 0.72, green: 0.48, blue: 0.22, alpha: 1.0)
                : UIColor(red: 0.30, green: 0.52, blue: 0.72, alpha: 1.0))
        fill.eulerAngles = SCNVector3(0.4, -0.9, 0)
        scene.rootNode.addChildNode(fill)

        let sphere = SCNSphere(radius: 1.0)
        sphere.segmentCount = 128
        let mat = SCNMaterial()
        mat.lightingModel = .lambert
        if let diffuseImg = Coordinator.loadBundleImage("earth_diffuse_night_4k") {
            mat.diffuse.contents = diffuseImg
            mat.diffuse.mipFilter = .linear
            mat.diffuse.maxAnisotropy = 8
        } else {
            mat.diffuse.contents = UIColor(red: 0.03, green: 0.04, blue: 0.07, alpha: 1.0)
        }
        mat.specular.contents = UIColor.black
        mat.shininess = 0.0
        if let nightImg = Coordinator.loadBundleImage("earth_night_lights_4k") {
            mat.emission.contents = nightImg
            mat.emission.intensity = occultTheme ? 0.72 : (chronoTheme ? 0.84 : 1.06)
            mat.emission.mipFilter = .linear
            mat.emission.maxAnisotropy = 8
        }
        if occultTheme {
            mat.shaderModifiers = [
                .fragment: """
                #pragma body
                float wpNdotV = clamp(dot(normalize(_surface.normal), normalize(_surface.view)), 0.0, 1.0);
                float wpRim = pow(1.0 - wpNdotV, 4.4) * 0.46;
                _output.color.rgb = _output.color.rgb * vec3(0.76, 0.70, 0.90) + vec3(0.16, 0.50, 0.58) * wpRim + vec3(0.28, 0.06, 0.14) * pow(1.0 - wpNdotV, 7.0) * 0.55;
                """
            ]
        } else if chronoTheme {
            mat.shaderModifiers = [
                .fragment: """
                #pragma body
                float wpNdotV = clamp(dot(normalize(_surface.normal), normalize(_surface.view)), 0.0, 1.0);
                float wpRim = pow(1.0 - wpNdotV, 4.6) * 0.44;
                _output.color.rgb = _output.color.rgb * vec3(1.12, 0.90, 0.62) + vec3(0.78, 0.54, 0.20) * wpRim;
                """
            ]
        } else {
            mat.shaderModifiers = [
                .fragment: """
                #pragma body
                float wpNdotV = clamp(dot(normalize(_surface.normal), normalize(_surface.view)), 0.0, 1.0);
                float wpRim = pow(1.0 - wpNdotV, 5.2) * 0.34;
                _output.color.rgb += vec3(0.12, 0.56, 0.82) * wpRim;
                """
            ]
        }
        sphere.materials = [mat]
        spinNode.addChildNode(SCNNode(geometry: sphere))
        context.coordinator.earthMaterial = mat

        let cablesRoot = SCNNode()
        spinNode.addChildNode(cablesRoot)
        context.coordinator.cablesRoot = cablesRoot

        let arcsRoot = SCNNode()
        spinNode.addChildNode(arcsRoot)
        context.coordinator.arcsRoot = arcsRoot

        let markersRoot = SCNNode()
        spinNode.addChildNode(markersRoot)
        context.coordinator.markersRoot = markersRoot

        context.coordinator.lastFocusRevision = focusRevision
        context.coordinator.updateLayers(
            points: points,
            arcs: arcs,
            cables: cables,
            emphasizeCables: emphasizeCables,
            selectedID: selectedID,
            occultTheme: occultTheme,
            chronoTheme: chronoTheme
        )
        context.coordinator.setAutoSpin(enabled: isAutoTouring)
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {
        if let sunNode = context.coordinator.sunNode {
            let sv = WorldPulseMath.subsolarVector(at: solarDate, radius: 10.0)
            sunNode.position = SCNVector3(Float(sv.x), Float(sv.y), Float(sv.z))
            sunNode.look(at: SCNVector3(0, 0, 0))
        }
        context.coordinator.updateLayers(
            points: points,
            arcs: arcs,
            cables: cables,
            emphasizeCables: emphasizeCables,
            selectedID: selectedID,
            occultTheme: occultTheme,
            chronoTheme: chronoTheme
        )
        if context.coordinator.lastFocusRevision != focusRevision {
            context.coordinator.lastFocusRevision = focusRevision
            if let root = context.coordinator.globeRoot, let spin = context.coordinator.spinNode {
                let target = SCNVector3(Float(pitchDeg * .pi / 180.0), Float(yawDeg * .pi / 180.0), 0)
                spin.removeAction(forKey: "wpAutoSpin")
                context.coordinator.isSpinning = false
                SCNTransaction.begin()
                SCNTransaction.animationDuration = isAutoTouring ? 1.45 : 0.55
                SCNTransaction.animationTimingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                spin.eulerAngles = SCNVector3(0, 0, 0)
                root.eulerAngles = target
                SCNTransaction.commit()
            }
        }
        context.coordinator.setAutoSpin(enabled: isAutoTouring)
    }

    final class Coordinator {
        var globeRoot: SCNNode?
        var spinNode: SCNNode?
        var sunNode: SCNNode?
        var earthMaterial: SCNMaterial?
        var cablesRoot: SCNNode?
        var arcsRoot: SCNNode?
        var markersRoot: SCNNode?
        var lastFocusRevision: Int = -1
        var isSpinning: Bool = false

        private var lastCablesSig: String = ""
        private var lastArcsSig: String = ""
        private var lastMarkersSig: String = ""

        private lazy var dotImage: UIImage = Self.makeRadialDotImage(size: 64)
        private lazy var ringImage: UIImage = Self.makeRingImage(size: 128)
        private lazy var reticleImage: UIImage = Self.makeReticleImage(size: 192)
        private lazy var laserGradientImage: UIImage = Self.makeLaserGradientImage(width: 16, height: 128)

        func setAutoSpin(enabled: Bool) {
            guard let spinNode else { return }
            if enabled && !isSpinning {
                isSpinning = true
                let spin = SCNAction.repeatForever(
                    SCNAction.rotateBy(x: 0, y: CGFloat.pi * 2.0, z: 0, duration: 95.0)
                )
                spinNode.runAction(spin, forKey: "wpAutoSpin")
            } else if !enabled && isSpinning {
                isSpinning = false
                spinNode.removeAction(forKey: "wpAutoSpin")
            }
        }

        func updateLayers(
            points: [WorldPulsePoint],
            arcs: [WorldPulseArc],
            cables: [WorldPulseCable],
            emphasizeCables: Bool,
            selectedID: String?,
            occultTheme: Bool,
            chronoTheme: Bool = false
        ) {
            updateCables(cables: cables, emphasize: emphasizeCables)
            updateArcs(arcs: arcs, occultTheme: occultTheme, chronoTheme: chronoTheme)
            updateMarkers(points: points, selectedID: selectedID)
        }

        private func updateCables(cables: [WorldPulseCable], emphasize: Bool) {
            guard let cablesRoot else { return }
            let sig = "\(emphasize)|" + cables.map { "\($0.id):\($0.status)" }.joined(separator: ",")
            guard sig != lastCablesSig else { return }
            lastCablesSig = sig
            cablesRoot.childNodes.forEach { $0.removeFromParentNode() }

            for cb in cables {
                let pts = WorldPulseMath.subdividePolylineOnSphere(coords: cb.coordinates, radius: 1.0022, maxStepDeg: 2.8)
                guard pts.count >= 2 else { continue }
                let color: UIColor
                if cb.status == "watch" {
                    color = emphasize
                        ? UIColor(red: 0.96, green: 0.56, blue: 0.24, alpha: 0.90)
                        : UIColor(red: 0.78, green: 0.44, blue: 0.24, alpha: 0.48)
                } else {
                    color = emphasize
                        ? UIColor(red: 0.22, green: 0.76, blue: 0.98, alpha: 0.78)
                        : UIColor(red: 0.16, green: 0.46, blue: 0.72, alpha: 0.34)
                }
                if let geo = Self.makePolylineGeometry(points: pts, color: color) {
                    cablesRoot.addChildNode(SCNNode(geometry: geo))
                }
            }
        }

        private func updateArcs(arcs: [WorldPulseArc], occultTheme: Bool, chronoTheme: Bool = false) {
            guard let arcsRoot else { return }
            let sig = "\(occultTheme)|\(chronoTheme)|" + arcs.map { "\($0.id):\($0.severity)" }.joined(separator: ",")
            guard sig != lastArcsSig else { return }
            lastArcsSig = sig
            arcsRoot.childNodes.forEach { $0.removeFromParentNode() }

            for (idx, arc) in arcs.enumerated() {
                let pts = WorldPulseMath.greatCircleArc(
                    fromLat: arc.from_lat,
                    fromLon: arc.from_lon,
                    toLat: arc.to_lat,
                    toLon: arc.to_lon,
                    segments: 36,
                    baseRadius: 1.003,
                    maxPeakAltitude: (occultTheme || chronoTheme) ? 0.11 : 0.088
                )
                guard pts.count >= 2 else { continue }
                let baseColor: UIColor = {
                    if chronoTheme {
                        switch arc.category {
                        case "finance": return UIColor(red: 0.96, green: 0.78, blue: 0.34, alpha: 0.72)
                        case "maritime": return UIColor(red: 0.98, green: 0.86, blue: 0.50, alpha: 0.84)
                        default: return UIColor(red: 0.84, green: 0.56, blue: 0.26, alpha: 0.62)
                        }
                    }
                    if occultTheme {
                        switch arc.category {
                        case "finance": return UIColor(red: 0.94, green: 0.74, blue: 0.30, alpha: 0.64)
                        case "maritime": return UIColor(red: 0.14, green: 0.88, blue: 0.60, alpha: 0.60)
                        default: return UIColor(red: 0.72, green: 0.40, blue: 0.96, alpha: 0.56)
                        }
                    }
                    if arc.severity == "high" {
                        return UIColor(red: 1.0, green: 0.36, blue: 0.28, alpha: 0.82)
                    }
                    switch arc.category {
                    case "finance": return UIColor(red: 1.0, green: 0.78, blue: 0.28, alpha: 0.56)
                    case "maritime": return UIColor(red: 0.22, green: 0.90, blue: 0.70, alpha: 0.62)
                    default: return UIColor(red: 0.28, green: 0.80, blue: 1.0, alpha: 0.44)
                    }
                }()
                if let geo = Self.makePolylineGeometry(points: pts, color: baseColor) {
                    arcsRoot.addChildNode(SCNNode(geometry: geo))
                }

                if idx % 2 == 0 || arc.severity == "high" || occultTheme || chronoTheme {
                    let pktPlane = SCNPlane(width: (occultTheme || chronoTheme) ? 0.018 : 0.015, height: (occultTheme || chronoTheme) ? 0.018 : 0.015)
                    let pMat = SCNMaterial()
                    pMat.diffuse.contents = dotImage
                    pMat.emission.contents = dotImage
                    pMat.multiply.contents = baseColor.withAlphaComponent(1.0)
                    pMat.isDoubleSided = true
                    pMat.blendMode = .add
                    pMat.writesToDepthBuffer = false
                    pMat.readsFromDepthBuffer = true
                    pktPlane.materials = [pMat]
                    let pktNode = SCNNode(geometry: pktPlane)
                    let bill = SCNBillboardConstraint()
                    bill.freeAxes = .all
                    pktNode.constraints = [bill]

                    let duration = arc.severity == "high" ? 3.4 : (4.8 + Double(idx % 5) * 0.6)
                    let phaseOffset = Double(idx) * 0.27
                    let count = pts.count - 1
                    let travel = SCNAction.customAction(duration: duration) { node, elapsed in
                        let rawT = (Double(elapsed) / duration + phaseOffset).truncatingRemainder(dividingBy: 1.0)
                        let fIdx = rawT * Double(count)
                        let i0 = min(count - 1, max(0, Int(floor(fIdx))))
                        let frac = Float(fIdx - Double(i0))
                        let a = pts[i0]
                        let b = pts[i0 + 1]
                        node.position = SCNVector3(
                            Float(a.x) + (Float(b.x) - Float(a.x)) * frac,
                            Float(a.y) + (Float(b.y) - Float(a.y)) * frac,
                            Float(a.z) + (Float(b.z) - Float(a.z)) * frac
                        )
                    }
                    pktNode.runAction(SCNAction.repeatForever(travel))
                    arcsRoot.addChildNode(pktNode)
                }
            }
        }

        private func updateMarkers(points: [WorldPulsePoint], selectedID: String?) {
            guard let markersRoot else { return }
            let sig = "\(selectedID ?? "")|" + points.map { "\($0.id):\($0.subkind ?? ""):\($0.severity)" }.joined(separator: ",")
            guard sig != lastMarkersSig else { return }
            lastMarkersSig = sig
            markersRoot.childNodes.forEach { $0.removeFromParentNode() }

            for pt in points {
                let isSelected = (pt.id == selectedID)
                let color = WorldPulsePalette.uiColor(for: pt)
                let normalVec = WorldPulseMath.spherePoint(latDeg: pt.lat, lonDeg: pt.lon, radius: 1.0).normalized()
                let anchor = SCNNode()
                let baseR: Double = 1.0028
                anchor.position = SCNVector3(Float(normalVec.x * baseR), Float(normalVec.y * baseR), Float(normalVec.z * baseR))

                let up = SCNVector3(0, 1, 0)
                let nx = Float(normalVec.x), ny = Float(normalVec.y), nz = Float(normalVec.z)
                let cx = up.y * nz - up.z * ny
                let cy = up.z * nx - up.x * nz
                let cz = up.x * ny - up.y * nx
                let dotVal = max(-1.0, min(1.0, Double(ny)))
                let cLen = sqrt(Double(cx * cx + cy * cy + cz * cz))
                if cLen > 0.0001 {
                    anchor.rotation = SCNVector4(cx / Float(cLen), cy / Float(cLen), cz / Float(cLen), Float(acos(dotVal)))
                } else if dotVal < 0 {
                    anchor.rotation = SCNVector4(1, 0, 0, Float.pi)
                }

                let isOccultBeacon = (pt.subkind == "ghost" || pt.subkind == "ufo" || pt.subkind == "fireball")
                let discSize: CGFloat = isSelected ? 0.036 : (isOccultBeacon ? 0.025 : (pt.severity == "high" ? 0.024 : 0.017))
                let disc = SCNPlane(width: discSize, height: discSize)
                let dMat = SCNMaterial()
                dMat.diffuse.contents = dotImage
                dMat.emission.contents = dotImage
                dMat.multiply.contents = color
                dMat.blendMode = .add
                dMat.isDoubleSided = true
                dMat.writesToDepthBuffer = false
                disc.materials = [dMat]
                let discNode = SCNNode(geometry: disc)
                discNode.eulerAngles = SCNVector3(-Float.pi / 2, 0, 0)
                anchor.addChildNode(discNode)

                if isSelected || isOccultBeacon || pt.severity == "high" || pt.isChokepoint || pt.category == "market" {
                    let beamH: CGFloat = isSelected ? 0.145 : (pt.severity == "high" ? 0.085 : 0.048)
                    let beam = SCNCylinder(radius: isSelected ? 0.0022 : 0.0014, height: beamH)
                    beam.radialSegmentCount = 6
                    let bMat = SCNMaterial()
                    bMat.diffuse.contents = laserGradientImage
                    bMat.emission.contents = laserGradientImage
                    bMat.multiply.contents = color
                    bMat.blendMode = .add
                    bMat.writesToDepthBuffer = false
                    bMat.isDoubleSided = true
                    beam.materials = [bMat]
                    let beamNode = SCNNode(geometry: beam)
                    beamNode.position = SCNVector3(0, Float(beamH / 2.0), 0)
                    anchor.addChildNode(beamNode)
                }

                if isSelected || pt.severity == "high" || pt.subkind == "ufo" || pt.subkind == "fireball" || pt.isChokepoint {
                    let ringBase: CGFloat = isSelected ? 0.062 : (pt.subkind == "fireball" ? 0.052 : 0.042)
                    let ring = SCNPlane(width: ringBase, height: ringBase)
                    let rMat = SCNMaterial()
                    rMat.diffuse.contents = ringImage
                    rMat.emission.contents = ringImage
                    rMat.multiply.contents = color
                    rMat.blendMode = .add
                    rMat.isDoubleSided = true
                    rMat.writesToDepthBuffer = false
                    ring.materials = [rMat]
                    let ringNode = SCNNode(geometry: ring)
                    ringNode.eulerAngles = SCNVector3(-Float.pi / 2, 0, 0)
                    ringNode.position = SCNVector3(0, 0.0012, 0)
                    let dur: TimeInterval = (pt.subkind == "ufo" || pt.subkind == "fireball") ? 1.5 : 2.1
                    let expand = SCNAction.group([
                        SCNAction.scale(to: isSelected ? 2.5 : 2.1, duration: dur),
                        SCNAction.fadeOut(duration: dur)
                    ])
                    let reset = SCNAction.group([
                        SCNAction.scale(to: 0.65, duration: 0.0),
                        SCNAction.fadeIn(duration: 0.0)
                    ])
                    ringNode.runAction(SCNAction.repeatForever(SCNAction.sequence([reset, expand])))
                    anchor.addChildNode(ringNode)
                }

                if isSelected {
                    let ret = SCNPlane(width: 0.155, height: 0.155)
                    let rtMat = SCNMaterial()
                    rtMat.diffuse.contents = reticleImage
                    rtMat.emission.contents = reticleImage
                    rtMat.multiply.contents = color
                    rtMat.blendMode = .add
                    rtMat.isDoubleSided = true
                    rtMat.writesToDepthBuffer = false
                    ret.materials = [rtMat]
                    let retNode = SCNNode(geometry: ret)
                    retNode.eulerAngles = SCNVector3(-Float.pi / 2, 0, 0)
                    retNode.position = SCNVector3(0, 0.003, 0)
                    retNode.runAction(SCNAction.repeatForever(SCNAction.rotateBy(x: 0, y: 0, z: CGFloat.pi * 2.0, duration: 14.0)))
                    anchor.addChildNode(retNode)
                }

                markersRoot.addChildNode(anchor)
            }
        }

        static func loadBundleImage(_ name: String) -> UIImage? {
            guard let url = Bundle.main.url(forResource: name, withExtension: "jpg") else { return nil }
            return UIImage(contentsOfFile: url.path)
        }

        static func makePolylineGeometry(points: [WorldPulseMath.Vec3], color: UIColor) -> SCNGeometry? {
            guard points.count >= 2 else { return nil }
            let verts = points.map { SCNVector3(Float($0.x), Float($0.y), Float($0.z)) }
            var indices: [Int32] = []
            indices.reserveCapacity((points.count - 1) * 2)
            for i in 0..<(points.count - 1) {
                indices.append(Int32(i))
                indices.append(Int32(i + 1))
            }
            let vSource = SCNGeometrySource(vertices: verts)
            let element = SCNGeometryElement(indices: indices, primitiveType: .line)
            let geo = SCNGeometry(sources: [vSource], elements: [element])
            let mat = SCNMaterial()
            mat.lightingModel = .constant
            mat.diffuse.contents = color
            mat.emission.contents = color
            mat.blendMode = .add
            mat.writesToDepthBuffer = false
            geo.materials = [mat]
            return geo
        }

        static func makeStarfieldNode(count: Int, occult: Bool) -> SCNNode {
            var verts: [SCNVector3] = []
            verts.reserveCapacity(count)
            var seed: UInt64 = 0x5EED_19B0_C0DE
            func nextFloat() -> Float {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                return Float((seed >> 33) & 0xFFFF) / Float(0xFFFF)
            }
            for _ in 0..<count {
                let u = nextFloat() * 2.0 - 1.0
                let theta = nextFloat() * Float.pi * 2.0
                let r: Float = 15.0 + nextFloat() * 8.0
                let s = sqrt(max(0.0, 1.0 - u * u))
                verts.append(SCNVector3(r * s * cos(theta), r * u, r * s * sin(theta)))
            }
            let src = SCNGeometrySource(vertices: verts)
            let idx = (0..<count).map { Int32($0) }
            let elem = SCNGeometryElement(indices: idx, primitiveType: .point)
            elem.pointSize = 1.6
            elem.minimumPointScreenSpaceRadius = 0.8
            elem.maximumPointScreenSpaceRadius = 2.0
            let geo = SCNGeometry(sources: [src], elements: [elem])
            let mat = SCNMaterial()
            mat.lightingModel = .constant
            mat.diffuse.contents = occult
                ? UIColor(red: 0.78, green: 0.64, blue: 0.96, alpha: 0.38)
                : UIColor(red: 0.72, green: 0.82, blue: 0.96, alpha: 0.34)
            geo.materials = [mat]
            return SCNNode(geometry: geo)
        }

        static func makeRadialDotImage(size: Int) -> UIImage {
            let s = CGFloat(size)
            return UIGraphicsImageRenderer(size: CGSize(width: s, height: s)).image { ctx in
                let cg = ctx.cgContext
                let colors = [
                    UIColor.white.cgColor,
                    UIColor(white: 1.0, alpha: 0.65).cgColor,
                    UIColor(white: 1.0, alpha: 0.0).cgColor
                ] as CFArray
                let locs: [CGFloat] = [0.0, 0.28, 1.0]
                if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: locs) {
                    let c = CGPoint(x: s / 2, y: s / 2)
                    cg.drawRadialGradient(g, startCenter: c, startRadius: 0, endCenter: c, endRadius: s / 2, options: [])
                }
            }
        }

        static func makeRingImage(size: Int) -> UIImage {
            let s = CGFloat(size)
            return UIGraphicsImageRenderer(size: CGSize(width: s, height: s)).image { ctx in
                let cg = ctx.cgContext
                let c = CGPoint(x: s / 2, y: s / 2)
                cg.setStrokeColor(UIColor.white.withAlphaComponent(0.95).cgColor)
                cg.setLineWidth(3.0)
                cg.addArc(center: c, radius: s * 0.42, startAngle: 0, endAngle: .pi * 2, clockwise: false)
                cg.strokePath()
                cg.setStrokeColor(UIColor.white.withAlphaComponent(0.45).cgColor)
                cg.setLineWidth(1.5)
                cg.addArc(center: c, radius: s * 0.28, startAngle: 0, endAngle: .pi * 2, clockwise: false)
                cg.strokePath()
            }
        }

        static func makeReticleImage(size: Int) -> UIImage {
            let s = CGFloat(size)
            return UIGraphicsImageRenderer(size: CGSize(width: s, height: s)).image { ctx in
                let cg = ctx.cgContext
                let c = CGPoint(x: s / 2, y: s / 2)
                cg.setStrokeColor(UIColor.white.withAlphaComponent(0.95).cgColor)
                cg.setLineWidth(3.2)
                let outerR = s * 0.44
                for q in 0..<4 {
                    let start = CGFloat(q) * (.pi / 2.0) + 0.16
                    let end = CGFloat(q + 1) * (.pi / 2.0) - 0.16
                    cg.addArc(center: c, radius: outerR, startAngle: start, endAngle: end, clockwise: false)
                    cg.strokePath()
                }
                cg.setStrokeColor(UIColor.white.withAlphaComponent(0.55).cgColor)
                cg.setLineWidth(1.6)
                cg.addArc(center: c, radius: s * 0.30, startAngle: 0, endAngle: .pi * 2, clockwise: false)
                cg.strokePath()
                cg.setStrokeColor(UIColor.white.cgColor)
                cg.setLineWidth(2.6)
                for q in 0..<4 {
                    let a = CGFloat(q) * (.pi / 2.0)
                    cg.move(to: CGPoint(x: c.x + cos(a) * s * 0.22, y: c.y + sin(a) * s * 0.22))
                    cg.addLine(to: CGPoint(x: c.x + cos(a) * s * 0.49, y: c.y + sin(a) * s * 0.49))
                }
                cg.strokePath()
            }
        }

        static func makeLaserGradientImage(width: Int, height: Int) -> UIImage {
            let sz = CGSize(width: width, height: height)
            return UIGraphicsImageRenderer(size: sz).image { ctx in
                let cg = ctx.cgContext
                let colors = [
                    UIColor(white: 1.0, alpha: 0.0).cgColor,
                    UIColor(white: 1.0, alpha: 0.42).cgColor,
                    UIColor(white: 1.0, alpha: 1.0).cgColor
                ] as CFArray
                let locs: [CGFloat] = [0.0, 0.62, 1.0]
                if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: locs) {
                    cg.drawLinearGradient(g, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: sz.height), options: [])
                }
            }
        }
    }
}
