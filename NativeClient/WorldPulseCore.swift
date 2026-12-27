import Foundation

public enum NativeAppConfig {
    static let fallbackEdgeBaseURL = "http://cinema-edge.local:18880"
    static let fallbackTargetChat = "MyCinemaChannel"

    public static func resolve(
        envKey: String,
        infoKey: String,
        configKey: String,
        fallback: String,
        env: [String: String] = ProcessInfo.processInfo.environment,
        infoDict: [String: Any]? = Bundle.main.infoDictionary,
        configJSON: [String: Any]? = loadBundledConfig()
    ) -> String {
        if let v = env[envKey]?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty {
            return v
        }
        if let v = (infoDict?[infoKey] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty {
            return v
        }
        if let v = (configJSON?[configKey] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty {
            return v
        }
        return fallback
    }

    public static func loadBundledConfig() -> [String: Any]? {
        guard let url = Bundle.main.url(forResource: "config", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return obj
    }

    public static var defaultEdgeBaseURL: String {
        resolve(
            envKey: "CHATCINEMA_EDGE_URL",
            infoKey: "ChatCinemaDefaultEdgeURL",
            configKey: "edge_base_url",
            fallback: fallbackEdgeBaseURL
        ).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    public static var defaultTargetChat: String {
        resolve(
            envKey: "CHATCINEMA_TARGET_CHAT",
            infoKey: "ChatCinemaTargetChat",
            configKey: "target_chat_name",
            fallback: fallbackTargetChat
        )
    }
}

enum WarRoomNewsCategory: String, CaseIterable, Identifiable, Sendable {
    case all = "全部"
    case geopolitics = "地缘"
    case finance = "财经"
    case tech = "科技"

    var id: String { rawValue }

    var matchKey: String? {
        switch self {
        case .all: return nil
        case .geopolitics: return "geopolitics"
        case .finance: return "finance"
        case .tech: return "tech"
        }
    }
}

struct WorldPulseNewsItem: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let ts: String
    let age_label: String
    let source: String
    let category: String
    let severity: String
    let title: String
    let country_flag: String
    let location_zh: String
    let lat: Double?
    let lon: Double?
}

struct WorldPulseChokepointItem: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let name_zh: String
    let lat: Double
    let lon: Double
    let status: String
    let score: Int
    let desc_zh: String
    let live_note: String
}

struct WorldPulseQuakeItem: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let place: String
    let magnitude: Double
    let depth_km: Double
    let ts: String
    let age_label: String
    let severity: String
    let lat: Double
    let lon: Double
}

enum WorldPulsePillar: String, CaseIterable, Identifiable, Sendable {
    case globalWarRoom = "🌍 全球实时战情"
    case mysteryAtlas = "👻 各国怪谈与 UFO 地图"
    case historyToday = "⏳ 历史同日"

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .globalWarRoom: return "🌍 全球战情"
        case .mysteryAtlas: return "👻 怪谈地图"
        case .historyToday: return "⏳ 历史同日"
        }
    }
}

enum HistoryFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "全部史事"
    case eastAsia = "🏮 华夏东亚"
    case ancient = "🏺 1900前古史"
    case cultureSci = "🔭 艺文科学"
    case modern = "🎞 近现代"

    var id: String { rawValue }
}

struct HistoryDateCursor: Equatable, Sendable {
    var month: Int
    var day: Int

    var label: String {
        "\(month)月\(day)日"
    }

    var monthDayKey: String {
        String(format: "%02d-%02d", month, day)
    }

    static func todayYMD(referenceDate: Date = Date()) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 8 * 3600) ?? .current
        let c = cal.dateComponents([.year, .month, .day], from: referenceDate)
        return String(format: "%04d-%02d-%02d", c.year ?? 2026, c.month ?? 12, c.day ?? 25)
    }

    static func today(referenceDate: Date = Date()) -> HistoryDateCursor {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 8 * 3600) ?? .current
        let c = cal.dateComponents([.month, .day], from: referenceDate)
        return HistoryDateCursor(month: c.month ?? 12, day: c.day ?? 22)
    }

    func shifted(byDays delta: Int) -> HistoryDateCursor {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        var comps = DateComponents()
        comps.year = 2024 // leap year allows smooth Feb 29 browsing
        comps.month = month
        comps.day = day
        let base = cal.date(from: comps) ?? Date()
        let next = cal.date(byAdding: .day, value: delta, to: base) ?? base
        let nc = cal.dateComponents([.month, .day], from: next)
        return HistoryDateCursor(month: nc.month ?? month, day: nc.day ?? day)
    }

    func previousDay() -> HistoryDateCursor { shifted(byDays: -1) }
    func nextDay() -> HistoryDateCursor { shifted(byDays: 1) }
}

struct HistoryCounts: Codable, Equatable, Sendable {
    let total: Int
    let with_image: Int
    let with_video: Int
    let ancient: Int
    let east_asia: Int
    let culture_sci: Int
    let modern: Int

    static let empty = HistoryCounts(total: 0, with_image: 0, with_video: 0, ancient: 0, east_asia: 0, culture_sci: 0, modern: 0)
}

struct HistoryEventItem: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let month: Int
    let day: Int
    let year: Int
    let year_label: String
    let years_ago: Int
    let category: String
    let is_east_asia: Bool
    let country_flag: String
    let location_zh: String
    let lat: Double
    let lon: Double
    let title: String
    let subject_title: String
    let story: String
    let image_url: String?
    let video_url: String?
    let audio_url: String?
    let media_type: String
    let source: String

    var storyParagraphs: [String] {
        story
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    func resolvedImageURL(edgeBaseURL: URL) -> URL? {
        resolveEdgeMediaURL(image_url, edgeBaseURL: edgeBaseURL)
    }

    func resolvedVideoURL(edgeBaseURL: URL) -> URL? {
        resolveEdgeMediaURL(video_url, edgeBaseURL: edgeBaseURL)
    }

    var asWorldPulsePoint: WorldPulsePoint {
        let cat: String
        let sub: String
        if media_type == "video" {
            cat = "market"
            sub = "history_video"
        } else if category == "ancient" {
            cat = "infra"
            sub = "history_ancient"
        } else {
            cat = "aviation"
            sub = "history_image"
        }
        return WorldPulsePoint(
            id: id,
            lat: lat,
            lon: lon,
            category: cat,
            subkind: sub,
            severity: media_type == "video" ? "high" : (category == "ancient" ? "medium" : "low"),
            title: title,
            metric: "\(year_label) · \(location_zh)",
            magnitude: nil
        )
    }
}

struct HistoryChronoArc: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let from_lat: Double
    let from_lon: Double
    let to_lat: Double
    let to_lon: Double
    let category: String
    let severity: String
    let label: String

    var asWorldPulseArc: WorldPulseArc {
        WorldPulseArc(
            id: id,
            from_lat: from_lat,
            from_lon: from_lon,
            to_lat: to_lat,
            to_lon: to_lon,
            category: category,
            severity: severity,
            label: label
        )
    }
}

enum WorldPulseLiveTime {
    static func formatCSTLabel(isoUTC: String, explicitLabel: String? = nil) -> String {
        if let explicit = explicitLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            return explicit
        }
        let trimmed = isoUTC.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "离线" {
            return "离线快照"
        }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        let parsedDate: Date? = iso.date(from: trimmed) ?? {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = TimeZone(secondsFromGMT: 0)
            f.dateFormat = "yyyy-MM-dd HH:mm:ss"
            return f.date(from: String(trimmed.prefix(19)))
        }()
        guard let date = parsedDate else {
            return trimmed
        }
        var cal = Calendar(identifier: .gregorian)
        let cst = TimeZone(secondsFromGMT: 8 * 3600) ?? .current
        cal.timeZone = cst
        let comps = cal.dateComponents([.month, .day, .hour, .minute], from: date)
        let mm = comps.month ?? 1
        let dd = comps.day ?? 1
        let hh = comps.hour ?? 0
        let mi = comps.minute ?? 0
        return String(format: "今日 %d月%d日 · 更新于 %02d:%02d", mm, dd, hh, mi)
    }
}

struct HistoryTodaySnapshot: Codable, Equatable, Sendable {
    let ok: Bool
    let stale: Bool
    let month: Int
    let day: Int
    let month_day: String?
    let date_label: String
    let updated_at: String
    let live_timestamp_label: String?
    let counts: HistoryCounts
    let chrono_arcs: [HistoryChronoArc]
    let events: [HistoryEventItem]

    init(
        ok: Bool,
        stale: Bool,
        month: Int,
        day: Int,
        date_label: String,
        updated_at: String,
        counts: HistoryCounts,
        chrono_arcs: [HistoryChronoArc],
        events: [HistoryEventItem],
        month_day: String? = nil,
        live_timestamp_label: String? = nil
    ) {
        self.ok = ok
        self.stale = stale
        self.month = month
        self.day = day
        self.month_day = month_day
        self.date_label = date_label
        self.updated_at = updated_at
        self.live_timestamp_label = live_timestamp_label
        self.counts = counts
        self.chrono_arcs = chrono_arcs
        self.events = events
    }

    var displayLiveTimestamp: String {
        WorldPulseLiveTime.formatCSTLabel(isoUTC: updated_at, explicitLabel: live_timestamp_label)
    }

    func filteredEvents(for filter: HistoryFilter) -> [HistoryEventItem] {
        switch filter {
        case .all:
            return events
        case .eastAsia:
            return events.filter { $0.is_east_asia }
        case .ancient:
            return events.filter { $0.year < 1900 || $0.category == "ancient" }
        case .cultureSci:
            return events.filter { $0.category == "culture_sci" }
        case .modern:
            return events.filter { $0.year >= 1900 }
        }
    }

    static let offlineFallback = HistoryTodaySnapshot(
        ok: false,
        stale: true,
        month: 12,
        day: 22,
        date_label: "12月22日",
        updated_at: "离线",
        counts: .empty,
        chrono_arcs: [],
        events: [
            HistoryEventItem(
                id: "ht-offline-1",
                month: 12,
                day: 22,
                year: 2007,
                year_label: "2007 年",
                years_ago: 19,
                category: "east_asia",
                is_east_asia: true,
                country_flag: "🇨🇳",
                location_zh: "中国·广东阳江海域",
                lat: 21.65,
                lon: 112.18,
                title: "南海一号古沉船整体打捞出水（离线兜底）",
                subject_title: "南海一号",
                story: "2007 年 12 月 22 日，宋朝海上丝绸之路古沉船南海一号在广东阳江海域整体打捞出水。\n\n连接边缘网关 :18880/api/v2/history-today 后将加载完整历史现场老照片、古画微推镜与历史新闻胶片短片。",
                image_url: nil,
                video_url: nil,
                audio_url: nil,
                media_type: "text",
                source: "离线兜底"
            )
        ]
    )
}

enum HistoryTodayParser {
    static func decode(data: Data) -> HistoryTodaySnapshot {
        if let snap = try? JSONDecoder().decode(HistoryTodaySnapshot.self, from: data) {
            return snap
        }
        return .offlineFallback
    }
}

private func resolveEdgeMediaURL(_ raw: String?, edgeBaseURL: URL) -> URL? {
    guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
    if s.hasPrefix("http://") || s.hasPrefix("https://") {
        return URL(string: s)
    }
    var base = edgeBaseURL.absoluteString
    if base.hasSuffix("/") { base.removeLast() }
    let path = s.hasPrefix("/") ? s : ("/" + s)
    return URL(string: base + path)
}

enum MysteryFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "全部异闻"
    case southeastAsia = "🏮 东南亚怪谈"
    case japanKorea = "⛩️ 日韩心灵"
    case worldFolklore = "🏰 各国诡案"
    case liveUapFireball = "🛸 实时 UFO/天象"

    var id: String { rawValue }
}

struct MysteryCounts: Codable, Equatable, Sendable {
    let southeast_asia: Int
    let japan_korea: Int
    let world_folklore: Int
    let uap_declassified: Int
    let live_items: Int
    let ley_lines: Int

    static let empty = MysteryCounts(southeast_asia: 0, japan_korea: 0, world_folklore: 0, uap_declassified: 0, live_items: 0, ley_lines: 0)
}

struct MysterySpaceWeather: Codable, Equatable, Sendable {
    let kp: Double?
    let scale: String
    let alert_summary: String
    let updated_at: String

    static let offline = MysterySpaceWeather(kp: nil, scale: "离线", alert_summary: "等待 NOAA 空间天气数据", updated_at: "")

    var badgeText: String {
        if let kp {
            return String(format: "Kp %.2f · %@", kp, scale)
        }
        return scale
    }
}

struct MysteryLeyLine: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let label: String
    let kind: String
    let from_lat: Double
    let from_lon: Double
    let to_lat: Double
    let to_lon: Double

    var asWorldPulseArc: WorldPulseArc {
        let cat: String
        switch kind {
        case "uap": cat = "maritime"
        case "ley": cat = "finance"
        default: cat = "aviation"
        }
        return WorldPulseArc(
            id: id,
            from_lat: from_lat,
            from_lon: from_lon,
            to_lat: to_lat,
            to_lon: to_lon,
            category: cat,
            severity: kind == "ley" ? "high" : "medium",
            label: label
        )
    }
}

struct MysteryDossierItem: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let region_group: String
    let beacon_kind: String
    let is_live: Bool
    let source: String
    let country_flag: String
    let location: String
    let era: String
    let threat_tier: String
    let rating: Int
    let title: String
    let taboo: String
    let lat: Double
    let lon: Double
    let story: String
    let metric: String
    let image_url: String?
    let is_new: Bool?
    let badge_label: String?

    init(
        id: String,
        region_group: String,
        beacon_kind: String,
        is_live: Bool,
        source: String,
        country_flag: String,
        location: String,
        era: String,
        threat_tier: String,
        rating: Int,
        title: String,
        taboo: String,
        lat: Double,
        lon: Double,
        story: String,
        metric: String,
        image_url: String? = nil,
        is_new: Bool? = nil,
        badge_label: String? = nil
    ) {
        self.id = id
        self.region_group = region_group
        self.beacon_kind = beacon_kind
        self.is_live = is_live
        self.source = source
        self.country_flag = country_flag
        self.location = location
        self.era = era
        self.threat_tier = threat_tier
        self.rating = rating
        self.title = title
        self.taboo = taboo
        self.lat = lat
        self.lon = lon
        self.story = story
        self.metric = metric
        self.image_url = image_url
        self.is_new = is_new
        self.badge_label = badge_label
    }

    var isNew48h: Bool {
        is_new == true
    }

    var displayLiveBadge: String {
        if let lbl = badge_label?.trimmingCharacters(in: .whitespacesAndNewlines), !lbl.isEmpty {
            return lbl
        }
        return isNew48h ? "NEW · 今日新采" : "LIVE"
    }

    func resolvedImageURL(edgeBaseURL: URL) -> URL? {
        resolveEdgeMediaURL(image_url, edgeBaseURL: edgeBaseURL)
    }

    var storyParagraphs: [String] {
        story
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    var starsText: String {
        let clamped = max(1, min(5, rating))
        return String(repeating: "★", count: clamped) + String(repeating: "☆", count: 5 - clamped)
    }

    var asWorldPulsePoint: WorldPulsePoint {
        let cat: String
        switch beacon_kind {
        case "ufo": cat = "aviation"
        case "fireball": cat = "market"
        default: cat = "natural"
        }
        return WorldPulsePoint(
            id: id,
            lat: lat,
            lon: lon,
            category: cat,
            subkind: beacon_kind,
            severity: rating >= 5 ? "high" : (rating >= 4 ? "medium" : "low"),
            title: title,
            metric: metric,
            magnitude: nil
        )
    }
}

struct MysteryAtlasSnapshot: Codable, Equatable, Sendable {
    let ok: Bool
    let stale: Bool
    let month_day: String?
    let rotation_date: String?
    let updated_at: String
    let live_timestamp_label: String?
    let counts: MysteryCounts
    let space_weather: MysterySpaceWeather
    let total_dossiers: Int
    let ley_lines: [MysteryLeyLine]
    let dossiers: [MysteryDossierItem]
    let live_items: [MysteryDossierItem]

    init(
        ok: Bool,
        stale: Bool,
        updated_at: String,
        counts: MysteryCounts,
        space_weather: MysterySpaceWeather,
        total_dossiers: Int,
        ley_lines: [MysteryLeyLine],
        dossiers: [MysteryDossierItem],
        live_items: [MysteryDossierItem],
        month_day: String? = nil,
        rotation_date: String? = nil,
        live_timestamp_label: String? = nil
    ) {
        self.ok = ok
        self.stale = stale
        self.month_day = month_day
        self.rotation_date = rotation_date
        self.updated_at = updated_at
        self.live_timestamp_label = live_timestamp_label
        self.counts = counts
        self.space_weather = space_weather
        self.total_dossiers = total_dossiers
        self.ley_lines = ley_lines
        self.dossiers = dossiers
        self.live_items = live_items
    }

    var displayLiveTimestamp: String {
        WorldPulseLiveTime.formatCSTLabel(isoUTC: updated_at, explicitLabel: live_timestamp_label)
    }

    var allItems: [MysteryDossierItem] {
        filteredItems(for: .all)
    }

    func filteredItems(for filter: MysteryFilter) -> [MysteryDossierItem] {
        let freshLive = live_items.filter { $0.isNew48h }
        let olderLive = live_items.filter { !$0.isNew48h }
        switch filter {
        case .all:
            guard !freshLive.isEmpty else {
                return dossiers + live_items
            }
            var merged: [MysteryDossierItem] = []
            var dIdx = 0
            var fIdx = 0
            let maxWeave = min(freshLive.count, 6)
            while dIdx < dossiers.count && fIdx < maxWeave {
                merged.append(dossiers[dIdx])
                dIdx += 1
                merged.append(freshLive[fIdx])
                fIdx += 1
            }
            if dIdx < dossiers.count {
                merged.append(contentsOf: dossiers[dIdx...])
            }
            if fIdx < freshLive.count {
                merged.append(contentsOf: freshLive[fIdx...])
            }
            merged.append(contentsOf: olderLive)
            return merged
        case .southeastAsia:
            return filteredItems(for: .all).filter { $0.region_group == "southeast_asia" }
        case .japanKorea:
            return filteredItems(for: .all).filter { $0.region_group == "japan_korea" }
        case .worldFolklore:
            return filteredItems(for: .all).filter { $0.region_group == "world_folklore" }
        case .liveUapFireball:
            let curatedUap = dossiers.filter { $0.region_group == "uap_declassified" || $0.beacon_kind == "ufo" || $0.beacon_kind == "fireball" }
            return freshLive + olderLive + curatedUap
        }
    }

    static let offlineFallback = MysteryAtlasSnapshot(
        ok: false,
        stale: true,
        updated_at: "离线",
        counts: .empty,
        space_weather: .offline,
        total_dossiers: 2,
        ley_lines: [
            MysteryLeyLine(id: "ley-fb-1", label: "南洋飞头降走廊", kind: "folklore", from_lat: 13.72, from_lon: 100.52, to_lat: 1.39, to_lon: 103.98)
        ],
        dossiers: [
            MysteryDossierItem(
                id: "off-sathorn",
                region_group: "southeast_asia",
                beacon_kind: "ghost",
                is_live: false,
                source: "离线兜底卷宗",
                country_flag: "🇹🇭",
                location: "泰国 · 曼谷沙吞区",
                era: "1990—1997",
                threat_tier: "S级凶楼",
                rating: 5,
                title: "沙吞鬼楼 Sathorn Unique（等待 :18880 同步全量 91 篇）",
                taboo: "请确认局域网边缘网关 :18880 在线以加载完整怪谈与实时 UFO 库。",
                lat: 13.7176,
                lon: 100.5150,
                story: "耸立在曼谷湄南河畔的沙吞独特塔因 1997 年金融风暴烂尾近三十年，高踞东南亚最著名鬼楼榜首。\n\n待连接 :18880/api/v2/mystery-atlas 后，系统将自动载入 91 篇深度中文卷宗及 NASA 火球与全球实时目击。\n\n本条为离线兜底展示。",
                metric: "离线兜底"
            ),
            MysteryDossierItem(
                id: "off-nimitz",
                region_group: "uap_declassified",
                beacon_kind: "ufo",
                is_live: false,
                source: "离线兜底卷宗",
                country_flag: "🇺🇸",
                location: "美国 · 圣地亚哥西南海域",
                era: "2004 年",
                threat_tier: "五角大楼解密",
                rating: 5,
                title: "Nimitz “井字糖”UAP（离线兜底）",
                taboo: "连接 :18880 后加载实时 NASA 火球与社区 UFO 译报。",
                lat: 31.4900,
                lon: -117.9000,
                story: "2004 年 11 月美国海军航母打击群在圣地亚哥西南海域拦截到纯白无翼椭圆柱体 UAP，2020 年由五角大楼正式解密 FLIR1 影像。\n\n连接 :18880 后将同步加载全量官方解密档案与实时火球监测。\n\n本条为离线兜底展示。",
                metric: "离线兜底"
            )
        ],
        live_items: []
    )
}

enum MysteryAtlasParser {
    static func decode(data: Data) -> MysteryAtlasSnapshot {
        let decoder = JSONDecoder()
        if let snap = try? decoder.decode(MysteryAtlasSnapshot.self, from: data) {
            return snap
        }
        return .offlineFallback
    }
}

enum WorldPulseFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "全域态势"
    case financeRoutes = "金融与航道"
    case seismicCables = "地震与光缆"

    var id: String { rawValue }
}

struct WorldPulsePoint: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let lat: Double
    let lon: Double
    let category: String
    let subkind: String?
    let severity: String
    let title: String
    let metric: String
    let magnitude: Double?

    init(
        id: String,
        lat: Double,
        lon: Double,
        category: String,
        subkind: String? = nil,
        severity: String,
        title: String,
        metric: String,
        magnitude: Double? = nil
    ) {
        self.id = id
        self.lat = lat
        self.lon = lon
        self.category = category
        self.subkind = subkind
        self.severity = severity
        self.title = title
        self.metric = metric
        self.magnitude = magnitude
    }

    var isFinanceOrRoute: Bool {
        category == "market" || subkind == "chokepoint" || (category == "aviation" && severity != "low")
    }

    var isSeismicOrInfra: Bool {
        category == "natural" || category == "infra"
    }

    var isChokepoint: Bool {
        subkind == "chokepoint"
    }
}

struct WorldPulseArc: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let from_lat: Double
    let from_lon: Double
    let to_lat: Double
    let to_lon: Double
    let category: String
    let severity: String
    let label: String
}

struct WorldPulseCable: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let status: String
    let coordinates: [[Double]]
}

struct WorldPulseIntelItem: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let ts: String
    let category: String
    let severity: String
    let title: String
    let detail: String
    let lat: Double?
    let lon: Double?
}

struct WorldPulseMarket: Codable, Equatable, Identifiable, Sendable {
    let symbol: String
    let name: String
    let price: Double
    let change: Double

    var id: String { symbol }
    var formattedPrice: String {
        let fmt = NumberFormatter()
        fmt.numberStyle = .decimal
        fmt.maximumFractionDigits = price >= 100 ? 1 : 2
        fmt.minimumFractionDigits = price >= 100 ? 1 : 2
        return fmt.string(from: NSNumber(value: price)) ?? String(format: "%.2f", price)
    }
    var formattedChange: String {
        change >= 0 ? String(format: "+%.2f%%", change) : String(format: "%.2f%%", change)
    }
}

struct WorldPulseCounts: Codable, Equatable, Sendable {
    let market: Int
    let aviation: Int
    let natural: Int
    let infra: Int

    static let empty = WorldPulseCounts(market: 0, aviation: 0, natural: 0, infra: 0)
}

struct WorldPulseSnapshot: Codable, Equatable, Sendable {
    let ok: Bool
    let stale: Bool
    let collector_mode: String
    let month_day: String?
    let updated_at: String
    let live_timestamp_label: String?
    let macro_verdict: String
    let counts: WorldPulseCounts
    let total_points: Int
    let markets: [WorldPulseMarket]
    let points: [WorldPulsePoint]
    let arcs: [WorldPulseArc]
    let cables: [WorldPulseCable]
    let ticker_intel: [WorldPulseIntelItem]
    let live_news: [WorldPulseNewsItem]
    let chokepoints: [WorldPulseChokepointItem]
    let recent_quakes: [WorldPulseQuakeItem]

    var displayLiveTimestamp: String {
        WorldPulseLiveTime.formatCSTLabel(isoUTC: updated_at, explicitLabel: live_timestamp_label)
    }

    init(
        ok: Bool,
        stale: Bool,
        updated_at: String,
        macro_verdict: String,
        counts: WorldPulseCounts,
        total_points: Int,
        markets: [WorldPulseMarket],
        points: [WorldPulsePoint],
        arcs: [WorldPulseArc] = [],
        cables: [WorldPulseCable] = [],
        ticker_intel: [WorldPulseIntelItem] = [],
        live_news: [WorldPulseNewsItem] = [],
        chokepoints: [WorldPulseChokepointItem] = [],
        recent_quakes: [WorldPulseQuakeItem] = [],
        collector_mode: String = "mac-local-autonomous",
        month_day: String? = nil,
        live_timestamp_label: String? = nil
    ) {
        self.ok = ok
        self.stale = stale
        self.collector_mode = collector_mode
        self.month_day = month_day
        self.updated_at = updated_at
        self.live_timestamp_label = live_timestamp_label
        self.macro_verdict = macro_verdict
        self.counts = counts
        self.total_points = total_points
        self.markets = markets
        self.points = points
        self.arcs = arcs
        self.cables = cables
        self.ticker_intel = ticker_intel
        self.live_news = live_news
        self.chokepoints = chokepoints
        self.recent_quakes = recent_quakes
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decode(Bool.self, forKey: .ok)
        stale = try c.decode(Bool.self, forKey: .stale)
        collector_mode = try c.decodeIfPresent(String.self, forKey: .collector_mode) ?? "legacy"
        month_day = try c.decodeIfPresent(String.self, forKey: .month_day)
        updated_at = try c.decode(String.self, forKey: .updated_at)
        live_timestamp_label = try c.decodeIfPresent(String.self, forKey: .live_timestamp_label)
        macro_verdict = try c.decodeIfPresent(String.self, forKey: .macro_verdict) ?? "UNKNOWN"
        counts = try c.decodeIfPresent(WorldPulseCounts.self, forKey: .counts) ?? .empty
        total_points = try c.decodeIfPresent(Int.self, forKey: .total_points) ?? 0
        markets = try c.decodeIfPresent([WorldPulseMarket].self, forKey: .markets) ?? []
        points = try c.decodeIfPresent([WorldPulsePoint].self, forKey: .points) ?? []
        arcs = try c.decodeIfPresent([WorldPulseArc].self, forKey: .arcs) ?? []
        cables = try c.decodeIfPresent([WorldPulseCable].self, forKey: .cables) ?? []
        ticker_intel = try c.decodeIfPresent([WorldPulseIntelItem].self, forKey: .ticker_intel) ?? []
        live_news = try c.decodeIfPresent([WorldPulseNewsItem].self, forKey: .live_news) ?? []
        chokepoints = try c.decodeIfPresent([WorldPulseChokepointItem].self, forKey: .chokepoints) ?? []
        recent_quakes = try c.decodeIfPresent([WorldPulseQuakeItem].self, forKey: .recent_quakes) ?? []
    }

    func filteredNews(for category: WarRoomNewsCategory) -> [WorldPulseNewsItem] {
        guard let key = category.matchKey else { return live_news }
        return live_news.filter { $0.category == key }
    }

    func filteredPoints(for filter: WorldPulseFilter) -> [WorldPulsePoint] {
        switch filter {
        case .all:
            return points
        case .financeRoutes:
            let focused = points.filter { $0.isFinanceOrRoute }
            return focused.isEmpty ? points.filter { $0.category == "market" || $0.category == "aviation" } : focused
        case .seismicCables:
            let focused = points.filter { $0.isSeismicOrInfra }
            return focused.isEmpty ? points : focused
        }
    }

    func filteredArcs(for filter: WorldPulseFilter) -> [WorldPulseArc] {
        switch filter {
        case .all:
            return arcs
        case .financeRoutes:
            return arcs
        case .seismicCables:
            return arcs.filter { $0.category == "maritime" }
        }
    }

    func filteredIntel(for filter: WorldPulseFilter) -> [WorldPulseIntelItem] {
        switch filter {
        case .all:
            return ticker_intel
        case .financeRoutes:
            let focused = ticker_intel.filter { $0.category == "news" || $0.category == "strait" || $0.category == "macro" || $0.category == "aviation" }
            return focused.isEmpty ? ticker_intel : focused
        case .seismicCables:
            let focused = ticker_intel.filter { $0.category == "quake" || $0.category == "strait" || $0.category == "risk" }
            return focused.isEmpty ? ticker_intel : focused
        }
    }

    func showsCables(for filter: WorldPulseFilter) -> Bool {
        true
    }

    func emphasizeCables(for filter: WorldPulseFilter) -> Bool {
        filter == .seismicCables
    }

    static let offlineFallback = WorldPulseSnapshot(
        ok: false,
        stale: true,
        updated_at: "离线",
        macro_verdict: "UNAVAILABLE",
        counts: .empty,
        total_points: 0,
        markets: [],
        points: [
            WorldPulsePoint(id: "hub-sh", lat: 31.2304, lon: 121.4737, category: "market", subkind: "exchange", severity: "low", title: "Shanghai · 离线模式", metric: "等待 :18880 连接"),
            WorldPulsePoint(id: "hub-tyo", lat: 35.6762, lon: 139.6503, category: "market", subkind: "exchange", severity: "low", title: "Tokyo · 离线模式", metric: "等待 :18880 连接"),
            WorldPulsePoint(id: "hub-ldn", lat: 51.5074, lon: -0.1278, category: "market", subkind: "exchange", severity: "low", title: "London · 离线模式", metric: "等待 :18880 连接"),
            WorldPulsePoint(id: "hub-nyc", lat: 40.7128, lon: -74.0060, category: "market", subkind: "exchange", severity: "low", title: "New York · 离线模式", metric: "等待 :18880 连接")
        ],
        arcs: [],
        cables: [],
        ticker_intel: []
    )
}

enum WorldPulseMath {
    struct Vec3: Equatable, Sendable {
        let x: Double
        let y: Double
        let z: Double

        var length: Double { sqrt(x * x + y * y + z * z) }

        func normalized() -> Vec3 {
            let l = length
            guard l > 1e-12 else { return Vec3(x: 0, y: 0, z: 1) }
            return Vec3(x: x / l, y: y / l, z: z / l)
        }

        func dot(_ other: Vec3) -> Double {
            x * other.x + y * other.y + z * other.z
        }
    }

    /// Converts geographic (latitude, longitude) in degrees to a right-handed 3D point on a sphere of radius `r`.
    /// Matches verified SceneKit SCNSphere equirectangular UV:
    /// (0, 0) -> (0, 0, +r) [u=0.5], (0, +90) -> (+r, 0, 0) [u=0.75], (0, -90) -> (-r, 0, 0) [u=0.25], (+90, 0) -> (0, +r, 0).
    static func spherePoint(latDeg: Double, lonDeg: Double, radius: Double = 1.0) -> Vec3 {
        let phi = latDeg * Double.pi / 180.0
        let theta = lonDeg * Double.pi / 180.0
        let cosPhi = cos(phi)
        return Vec3(
            x: radius * cosPhi * sin(theta),
            y: radius * sin(phi),
            z: radius * cosPhi * cos(theta)
        )
    }

    /// Returns Euler (pitchX, yawY) angles in radians to bring a (lat, lon) point toward the +Z camera.
    static func cameraFocusAngles(latDeg: Double, lonDeg: Double) -> (pitchX: Double, yawY: Double) {
        let pitchX = max(-1.10, min(1.10, latDeg * Double.pi / 180.0))
        let yawY = -lonDeg * Double.pi / 180.0
        return (pitchX, yawY)
    }

    /// Computes approximate real UTC subsolar point (solar declination latitude, hour-angle longitude)
    /// for accurate day/night terminator lighting on the 3D globe.
    static func subsolarPoint(at date: Date) -> (latDeg: Double, lonDeg: Double) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let comps = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let dayOfYear = Double(cal.ordinality(of: .day, in: .year, for: date) ?? 172)
        let hourUTC = Double(comps.hour ?? 12) + Double(comps.minute ?? 0) / 60.0 + Double(comps.second ?? 0) / 3600.0
        // Solar declination approximation accurate within ~0.5 deg year-round.
        let gamma = 2.0 * Double.pi / 365.0 * (dayOfYear - 81.0)
        let declDeg = 23.44 * sin(gamma)
        // At 12:00 UTC the subsolar meridian is ~0 deg; at 00:00 UTC it is +/-180 deg.
        var lonDeg = (12.0 - hourUTC) * 15.0
        while lonDeg > 180.0 { lonDeg -= 360.0 }
        while lonDeg < -180.0 { lonDeg += 360.0 }
        return (declDeg, lonDeg)
    }

    static func subsolarVector(at date: Date, radius: Double = 1.0) -> Vec3 {
        let sp = subsolarPoint(at: date)
        return spherePoint(latDeg: sp.latDeg, lonDeg: sp.lonDeg, radius: radius)
    }

    /// Generates smooth spherical SLERP great-circle arc points raised parabolically above `baseRadius`.
    static func greatCircleArc(
        fromLat: Double,
        fromLon: Double,
        toLat: Double,
        toLon: Double,
        segments: Int = 40,
        baseRadius: Double = 1.003,
        maxPeakAltitude: Double = 0.088
    ) -> [Vec3] {
        let a = spherePoint(latDeg: fromLat, lonDeg: fromLon, radius: 1.0).normalized()
        let b = spherePoint(latDeg: toLat, lonDeg: toLon, radius: 1.0).normalized()
        let dotVal = max(-1.0, min(1.0, a.dot(b)))
        let omega = acos(dotVal)
        let count = max(4, segments)
        if omega < 1e-4 {
            return [Vec3(x: a.x * baseRadius, y: a.y * baseRadius, z: a.z * baseRadius)]
        }
        let peak = min(maxPeakAltitude, max(0.022, (omega / Double.pi) * maxPeakAltitude * 1.45))
        let sinOmega = sin(omega)
        var pts: [Vec3] = []
        pts.reserveCapacity(count + 1)
        for i in 0...count {
            let t = Double(i) / Double(count)
            let wA = sin((1.0 - t) * omega) / sinOmega
            let wB = sin(t * omega) / sinOmega
            let dir = Vec3(
                x: wA * a.x + wB * b.x,
                y: wA * a.y + wB * b.y,
                z: wA * a.z + wB * b.z
            ).normalized()
            let r = baseRadius + sin(Double.pi * t) * peak
            pts.append(Vec3(x: dir.x * r, y: dir.y * r, z: dir.z * r))
        }
        return pts
    }

    /// Subdivides a [lat, lon] submarine cable polyline onto the sphere so long spans never clip inside the globe.
    static func subdividePolylineOnSphere(
        coords: [[Double]],
        radius: Double = 1.0018,
        maxStepDeg: Double = 2.8
    ) -> [Vec3] {
        guard coords.count >= 2 else { return [] }
        let maxStepRad = max(0.5, maxStepDeg) * Double.pi / 180.0
        var result: [Vec3] = []
        for idx in 0..<(coords.count - 1) {
            let p0 = coords[idx]
            let p1 = coords[idx + 1]
            guard p0.count >= 2, p1.count >= 2 else { continue }
            let a = spherePoint(latDeg: p0[0], lonDeg: p0[1], radius: 1.0).normalized()
            let b = spherePoint(latDeg: p1[0], lonDeg: p1[1], radius: 1.0).normalized()
            let dotVal = max(-1.0, min(1.0, a.dot(b)))
            let omega = acos(dotVal)
            let steps = max(1, Int(ceil(omega / maxStepRad)))
            let sinOmega = sin(omega)
            let startStep = (idx == 0) ? 0 : 1
            for s in startStep...steps {
                let t = Double(s) / Double(steps)
                let dir: Vec3
                if sinOmega < 1e-5 {
                    dir = a
                } else {
                    let wA = sin((1.0 - t) * omega) / sinOmega
                    let wB = sin(t * omega) / sinOmega
                    dir = Vec3(
                        x: wA * a.x + wB * b.x,
                        y: wA * a.y + wB * b.y,
                        z: wA * a.z + wB * b.z
                    ).normalized()
                }
                result.append(Vec3(x: dir.x * radius, y: dir.y * radius, z: dir.z * radius))
            }
        }
        return result
    }
}

enum WorldPulseParser {
    static func decode(data: Data) -> WorldPulseSnapshot {
        let decoder = JSONDecoder()
        if let snap = try? decoder.decode(WorldPulseSnapshot.self, from: data) {
            return snap
        }
        return .offlineFallback
    }
}
