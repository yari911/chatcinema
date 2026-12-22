// Display-only filename formatting, segment grouping, categorization, and playback history.
// Never changes file IDs, playback URLs, or stored Telegram titles.
import Foundation

enum NativeContentCategory: String, CaseIterable, Identifiable {
    case all = "全部"
    case salon = "文学沙龙"
    case aiVideo = "AI 影像"
    case other = "其他"
    var id: String { rawValue }
}

struct NativeMediaPresentation {
    let originalTitle: String
    let title: String
    let detail: String
    let episode: String?
    let badges: [String]
    let segmentIndex: Int?
    let segmentBadge: String?
    let resolutionBadge: String?
    let fpsBadge: String?
    let durationBadge: String?
    let effectiveDurationSeconds: Int?
    let groupKey: String
    let category: NativeContentCategory

    init(title original: String, durationSeconds: Int? = nil, width: Int? = nil, height: Int? = nil) {
        originalTitle = original
        var name = original.components(separatedBy: .controlCharacters).joined(separator: " ")
        name = Self.replace(Self.extensionExpression, in: name, with: "")
        name = Self.replace(Self.separatorExpression, in: name, with: " ")
        name = Self.clean(name)

        var episodeValue: String?
        if let expression = Self.episodeExpression,
           let match = expression.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)),
           let seasonRange = Range(match.range(at: 1), in: name),
           let episodeRange = Range(match.range(at: 2), in: name),
           let seasonNumber = Int(name[seasonRange]), let episodeNumber = Int(name[episodeRange]),
           let range = Range(match.range, in: name) {
            episodeValue = String(format: "S%02d · E%02d", seasonNumber, episodeNumber)
            name.replaceSubrange(range, with: " ")
            name = Self.clean(name)
        }
        episode = episodeValue

        // Extract and strip NLE editing timecode ranges (e.g. "00 00 00 000 00 43 54 299").
        var inferredDuration: Int?
        if let tcRange = Self.timecodeRangeExpression,
           let match = tcRange.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)),
           let range = Range(match.range, in: name) {
            let nums = (1...8).compactMap { idx -> Int? in
                guard let r = Range(match.range(at: idx), in: name) else { return nil }
                return Int(name[r])
            }
            if nums.count == 8, nums[1] < 60, nums[2] < 60, nums[5] < 60, nums[6] < 60 {
                let startSec = nums[0] * 3600 + nums[1] * 60 + nums[2]
                let endSec = nums[4] * 3600 + nums[5] * 60 + nums[6]
                if endSec > startSec {
                    inferredDuration = endSec - startSec
                }
                name.replaceSubrange(range, with: " ")
                name = Self.clean(name)
            }
        }
        if let tcSingle = Self.singleTimecodeExpression,
           let match = tcSingle.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)),
           let mRange = Range(match.range(at: 2), in: name), let sRange = Range(match.range(at: 3), in: name),
           let mm = Int(name[mRange]), let ss = Int(name[sRange]), mm < 60, ss < 60 {
            name = Self.replace(tcSingle, in: name, with: " ")
            name = Self.clean(name)
        }

        // Only remove a terminal, recognisable technical chain. A lone word such
        // as “Web” or “HD” can be part of the real title and must survive.
        var resolution: String?
        if let expression = Self.suffixExpression,
           let match = expression.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)),
           let range = Range(match.range, in: name) {
            let suffix = String(name[range])
            if Self.matches(Self.strongExpression, suffix) {
                if let re = Self.resolutionExpression,
                   let value = re.firstMatch(in: suffix, range: NSRange(suffix.startIndex..., in: suffix)),
                   let valueRange = Range(value.range, in: suffix) {
                    resolution = suffix[valueRange].lowercased()
                }
                name.removeSubrange(range)
                name = Self.clean(name)
            }
        }

        // Extract standalone salon/camera segment markers (seg1, seg02, seg-1, segment_2, 分段1).
        var segIndex: Int?
        var segBadge: String?
        if let segExpr = Self.segmentExpression,
           let match = segExpr.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)),
           let numRange = Range(match.range(at: 1), in: name),
           let num = Int(name[numRange]), num > 0, num < 1000,
           let fullRange = Range(match.range, in: name) {
            segIndex = num
            segBadge = "seg\(num)"
            name.replaceSubrange(fullRange, with: " ")
            name = Self.clean(name)
        }
        segmentIndex = segIndex
        segmentBadge = segBadge

        // Extract standalone 4K / 2K / UHD and FPS tokens from creator/salon filenames.
        var resToken: String? = resolution
        if let resExpr = Self.standaloneResExpression,
           let match = resExpr.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)),
           let fullRange = Range(match.range, in: name),
           let tokRange = Range(match.range(at: 1), in: name) {
            let tok = name[tokRange].uppercased()
            // Avoid stripping when token is the entire title (e.g. "4K.mp4").
            let stripped = Self.clean(name.replacingCharacters(in: fullRange, with: " "))
            if !stripped.isEmpty {
                resToken = (tok == "UHD" ? "4K" : tok)
                name = stripped
            }
        }
        if resToken == nil, let w = width, let h = height {
            let edge = max(w, h)
            if edge >= 3800 { resToken = "4K" }
            else if edge >= 2000 { resToken = "2K" }
            else if edge >= 1900 { resToken = "1080p" }
            else if edge >= 1200 { resToken = "720p" }
        }
        resolutionBadge = resToken

        var fpsToken: String?
        if let fpsExpr = Self.standaloneFpsExpression,
           let match = fpsExpr.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)),
           let fullRange = Range(match.range, in: name),
           let numRange = Range(match.range(at: 1), in: name) {
            let stripped = Self.clean(name.replacingCharacters(in: fullRange, with: " "))
            if !stripped.isEmpty {
                fpsToken = "\(name[numRange])fps"
                name = stripped
            }
        }
        fpsBadge = fpsToken

        // Normalize Chinese episode + date formatting: "第 10 期 (上) 2026-12-17" -> "第 10 期（上）· 2026-12-17"
        name = Self.normalizeChineseEpisode(name)
        name = Self.clean(name)

        let finalTitle = name.isEmpty ? original : name
        title = finalTitle

        let effDur = (durationSeconds != nil && durationSeconds! > 0) ? durationSeconds : inferredDuration
        effectiveDurationSeconds = effDur
        durationBadge = effDur.map(Self.formatDuration)

        var builtBadges: [String] = []
        if let resToken { builtBadges.append(resToken) }
        if let fpsToken { builtBadges.append(fpsToken) }
        if let durationBadge { builtBadges.append(durationBadge) }
        if let segBadge { builtBadges.append(segBadge) }
        badges = builtBadges

        let pieces = [episodeValue, resToken, fpsToken, durationBadge, segBadge].compactMap { $0 }
        detail = pieces.isEmpty ? "视频" : pieces.joined(separator: "  ·  ")

        let keyBase = finalTitle.lowercased()
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-·•")))
        groupKey = keyBase

        category = Self.classifyCategory(original: original, cleanedTitle: finalTitle,
                                         effectiveDuration: effDur, segmentIndex: segIndex)
    }

    static func formatDuration(_ seconds: Int) -> String {
        let s = max(0, seconds)
        let h = s / 3600
        let m = (s % 3600) / 60
        let sec = s % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, sec) }
        return String(format: "%d:%02d", m, sec)
    }

    private static func normalizeChineseEpisode(_ input: String) -> String {
        var out = input
        if let re = cnEpisodeExpression {
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out),
                                              withTemplate: "第 $1 期（$2）")
        }
        if let re = cnEpisodeDateExpression {
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out),
                                              withTemplate: "$1· $2-$3-$4")
        }
        if let re = standaloneDateDotExpression {
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out),
                                              withTemplate: "$1-$2-$3")
        }
        // Remove dangling separator dots/dashes left after stripping timecode or segment suffix.
        out = out.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-·")))
        return out
    }

    private static func classifyCategory(original: String, cleanedTitle: String,
                                         effectiveDuration: Int?, segmentIndex: Int?) -> NativeContentCategory {
        let haystack = (original + " " + cleanedTitle).lowercased()
        let salonKeywords = ["沙龙", "对谈", "访谈", "文学", "读书", "salon", "dialogue", "interview"]
        if salonKeywords.contains(where: haystack.contains) || matches(salonEpisodePattern, haystack) {
            return .salon
        }
        let aiKeywords = ["ai", "wan22", "seedvr", "comfy", "ember", "crucible", "nolan", "motif",
                          "previz", "vsr", "h3", "lookbook", "短剧", "短片", "样片", "studio"]
        if aiKeywords.contains(where: haystack.contains) {
            return .aiVideo
        }
        if let dur = effectiveDuration, dur > 0, dur <= 45, segmentIndex == nil {
            return .aiVideo
        }
        return .other
    }

    // Compile each fixed pattern once; no filename or unbounded title cache is retained.
    private static let extensionExpression = try? NSRegularExpression(pattern: #"(?i)\.(mp4|m4v|mkv|mov|avi|webm|ts|m2ts|mpg|mpeg|wmv|flv)$"#)
    private static let separatorExpression = try? NSRegularExpression(pattern: #"[._]+"#)
    private static let whitespaceExpression = try? NSRegularExpression(pattern: #"\s+"#)
    private static let episodeExpression = try? NSRegularExpression(pattern: #"(?i)(?<![\p{L}\p{N}])S([0-9]{1,3})E([0-9]{1,3})(?![\p{L}\p{N}])"#)
    private static let resolutionExpression = try? NSRegularExpression(pattern: #"(?i)(4320|2160|1080|720|576|480)[pi]"#)
    private static let strongExpression = try? NSRegularExpression(pattern: #"(?i)(?:4320|2160|1080|720|576|480)[pi]|[hx][ -]?26[45]|hevc|avc|web[ -]?(?:dl|rip)|blu[ -]?ray|bd(?:rip|remux)|brrip"#)
    private static let suffixExpression: NSRegularExpression? = {
        let token = #"(?:(?:4320|2160|1080|720|576|480)[pi]|web(?:[ -]?(?:dl|rip))?|blu[ -]?ray|bd(?:rip|remux)|brrip|remux|hdr10\+?|hdr|dv|sdr|hevc|avc|[hx][ -]?26[45]|aac(?:[ -]?[0-9]+)?|dts(?:[ -]?hd)?|ddp?[ -]?[0-9](?: [0-9])?|atmos|10bit|8bit)"#
        let suffixPattern = #"(?i)(?:^|\s+)"# + token + #"(?:[ -]+"# + token + #")*(?:-[A-Za-z][A-Za-z0-9]{1,30})?$"#
        return try? NSRegularExpression(pattern: suffixPattern)
    }()
    private static let timecodeRangeExpression = try? NSRegularExpression(
        pattern: #"(?<![0-9])([0-9]{2})[\s:-]([0-9]{2})[\s:-]([0-9]{2})[\s:-]([0-9]{3})[\s~-]+([0-9]{2})[\s:-]([0-9]{2})[\s:-]([0-9]{2})[\s:-]([0-9]{3})(?![0-9])"#
    )
    private static let singleTimecodeExpression = try? NSRegularExpression(
        pattern: #"(?<![0-9])([0-9]{2})[\s:-]([0-9]{2})[\s:-]([0-9]{2})[\s:-]([0-9]{3})(?![0-9])"#
    )
    private static let segmentExpression = try? NSRegularExpression(
        pattern: #"(?i)(?:^|[\s\-–—]+)(?:seg(?:ment)?[\s\-]*0*([0-9]{1,3})|part[\s\-]*0*([0-9]{1,3})|分段[\s\-]*0*([0-9]{1,3}))(?=$|[\s\-–—]+)"#
    )
    private static let standaloneResExpression = try? NSRegularExpression(
        pattern: #"(?i)(?:^|[\s\-–—]+)(4K|2K|UHD)(?=$|[\s\-–—]+)"#
    )
    private static let standaloneFpsExpression = try? NSRegularExpression(
        pattern: #"(?i)(?:^|[\s\-–—]+)(24|25|30|48|50|60|120)\s?fps(?=$|[\s\-–—]+)"#
    )
    private static let cnEpisodeExpression = try? NSRegularExpression(
        pattern: #"第\s*([0-9]{1,4})\s*期\s*[\(（]\s*([上下中一二三0-9]{1,3})\s*[\)）]"#
    )
    private static let cnEpisodeDateExpression = try? NSRegularExpression(
        pattern: #"(第\s*[0-9]{1,4}\s*期（[^）]+）)\s*(?:[-·•]\s*)?(20[0-9]{2})[\s\-/]([0-9]{2})[\s\-/]([0-9]{2})"#
    )
    private static let standaloneDateDotExpression = try? NSRegularExpression(
        pattern: #"(?<![0-9])(20[0-9]{2})[ ]+([0-9]{2})[ ]+([0-9]{2})(?![0-9])"#
    )
    private static let salonEpisodePattern = try? NSRegularExpression(pattern: #"第\s*[0-9]+\s*期"#)

    private static func replace(_ expression: NSRegularExpression?, in text: String, with replacement: String) -> String {
        guard let expression else { return text }
        return expression.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: replacement)
    }
    private static func clean(_ text: String) -> String {
        replace(whitespaceExpression, in: text, with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private static func matches(_ expression: NSRegularExpression?, _ text: String) -> Bool {
        guard let expression else { return false }
        return expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
}

struct NativeEpisodeGroup: Identifiable, Equatable {
    let id: String
    let title: String
    let groupKey: String
    let category: NativeContentCategory
    let segments: [NativeVideoItem]
    let totalDurationSeconds: Int?
    let badges: [String]
}

enum NativeCatalogEntry: Identifiable, Equatable {
    case single(NativeVideoItem, title: String, badges: [String], category: NativeContentCategory, durationSeconds: Int?)
    case collection(NativeEpisodeGroup)

    var id: String {
        switch self {
        case .single(let item, _, _, _, _): return item.id
        case .collection(let group): return group.id
        }
    }
    var title: String {
        switch self {
        case .single(_, let title, _, _, _): return title
        case .collection(let group): return group.title
        }
    }
    var category: NativeContentCategory {
        switch self {
        case .single(_, _, _, let category, _): return category
        case .collection(let group): return group.category
        }
    }
    var representative: NativeVideoItem {
        switch self {
        case .single(let item, _, _, _, _): return item
        case .collection(let group): return group.segments[0]
        }
    }
    var allItems: [NativeVideoItem] {
        switch self {
        case .single(let item, _, _, _, _): return [item]
        case .collection(let group): return group.segments
        }
    }
    var badges: [String] {
        switch self {
        case .single(_, _, let badges, _, _): return badges
        case .collection(let group): return group.badges
        }
    }
}

enum NativeSegmentGrouper {
    static func group(_ items: [NativeVideoItem]) -> [NativeCatalogEntry] {
        var bucketOrder: [String] = []
        var buckets: [String: [(NativeVideoItem, NativeMediaPresentation)]] = [:]
        var result: [NativeCatalogEntry] = []

        // First pass: identify keys with >= 2 distinct segmented items.
        for item in items {
            let pres = NativeMediaPresentation(title: item.title, durationSeconds: item.durationSeconds,
                                               width: item.width, height: item.height)
            if let _ = pres.segmentIndex, !pres.groupKey.isEmpty {
                if buckets[pres.groupKey] == nil { bucketOrder.append(pres.groupKey) }
                buckets[pres.groupKey, default: []].append((item, pres))
            }
        }
        var groupedKeys = Set<String>()
        for key in bucketOrder {
            guard let list = buckets[key] else { continue }
            let distinctSegs = Set(list.compactMap { $0.1.segmentIndex })
            if list.count >= 2 && distinctSegs.count >= 2 {
                groupedKeys.insert(key)
            }
        }

        // Second pass: emit in chronological order of first appearance.
        var emittedKeys = Set<String>()
        for item in items {
            let pres = NativeMediaPresentation(title: item.title, durationSeconds: item.durationSeconds,
                                               width: item.width, height: item.height)
            if pres.segmentIndex != nil, groupedKeys.contains(pres.groupKey) {
                guard emittedKeys.insert(pres.groupKey).inserted else { continue }
                let sorted = (buckets[pres.groupKey] ?? []).sorted { lhs, rhs in
                    let l = lhs.1.segmentIndex ?? 0
                    let r = rhs.1.segmentIndex ?? 0
                    if l != r { return l < r }
                    return lhs.0.messageID < rhs.0.messageID
                }
                let segItems = sorted.map(\.0)
                let durations = sorted.compactMap { $0.1.effectiveDurationSeconds }
                let totalDur = durations.isEmpty ? nil : durations.reduce(0, +)
                var colBadges = ["共 \(segItems.count) 段"]
                if let res = sorted.compactMap({ $0.1.resolutionBadge }).first { colBadges.append(res) }
                if let fps = sorted.compactMap({ $0.1.fpsBadge }).first { colBadges.append(fps) }
                if let totalDur, totalDur > 0 { colBadges.append(NativeMediaPresentation.formatDuration(totalDur)) }
                let group = NativeEpisodeGroup(
                    id: "col:\(pres.groupKey)",
                    title: sorted[0].1.title,
                    groupKey: pres.groupKey,
                    category: sorted[0].1.category,
                    segments: segItems,
                    totalDurationSeconds: totalDur,
                    badges: colBadges
                )
                result.append(.collection(group))
            } else {
                result.append(.single(item, title: pres.title, badges: pres.badges,
                                      category: pres.category, durationSeconds: pres.effectiveDurationSeconds))
            }
        }
        return result
    }
}

struct NativePlaybackProgress: Codable, Equatable {
    let itemID: String
    let streamID: String
    var positionSeconds: Double
    var durationSeconds: Double?
    var updatedAt: Date
    var completed: Bool
}

struct NativePlaybackHistoryStore {
    static let maxEntries = 500
    private(set) var records: [String: NativePlaybackProgress] = [:]
    private let fileURL: URL?

    init(fileURL: URL? = nil, records: [String: NativePlaybackProgress] = [:]) {
        self.fileURL = fileURL
        if let fileURL, records.isEmpty,
           let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([String: NativePlaybackProgress].self, from: data) {
            self.records = decoded
        } else {
            self.records = records
        }
    }

    static func defaultURL() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("ChatCinema-PlaybackProgress.json")
    }

    mutating func recordFinish(itemID: String, streamID: String, position: Double?, duration: Double?, now: Date = Date()) {
        guard !itemID.isEmpty else { return }
        let validPos = position.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        let validDur = duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? records[itemID]?.durationSeconds
        let completed: Bool
        let storedPos: Double
        if let pos = validPos {
            if let dur = validDur, pos >= max(3.0, dur - 5.0) {
                completed = true
                storedPos = 0
            } else if pos >= 3.0 {
                completed = false
                storedPos = pos
            } else {
                completed = false
                storedPos = 0
            }
        } else {
            completed = true
            storedPos = 0
        }
        records[itemID] = NativePlaybackProgress(
            itemID: itemID,
            streamID: streamID,
            positionSeconds: storedPos,
            durationSeconds: validDur,
            updatedAt: now,
            completed: completed
        )
        pruneIfNeeded()
        persist()
    }

    func resumeSeconds(for itemID: String) -> Int {
        guard let rec = records[itemID], !rec.completed, rec.positionSeconds >= 3.0 else { return 0 }
        return Int(rec.positionSeconds)
    }

    func progressFraction(for itemID: String, fallbackDuration: Int? = nil) -> Double? {
        guard let rec = records[itemID], !rec.completed, rec.positionSeconds >= 3.0 else { return nil }
        let dur = rec.durationSeconds ?? fallbackDuration.map(Double.init)
        guard let dur, dur > 0 else { return nil }
        return min(0.98, max(0.02, rec.positionSeconds / dur))
    }

    func resumeTarget(for group: NativeEpisodeGroup) -> (items: [NativeVideoItem], positionSeconds: Int) {
        // 1. Most recently partially watched segment
        let partial = group.segments.compactMap { item -> (NativeVideoItem, NativePlaybackProgress)? in
            guard let rec = records[item.id], !rec.completed, rec.positionSeconds >= 3.0 else { return nil }
            return (item, rec)
        }.max(by: { $0.1.updatedAt < $1.1.updatedAt })
        if let hit = partial, let idx = group.segments.firstIndex(where: { $0.id == hit.0.id }) {
            return (Array(group.segments[idx...]), Int(hit.1.positionSeconds))
        }
        // 2. First unwatched segment after completed ones
        if let idx = group.segments.firstIndex(where: { !(records[$0.id]?.completed ?? false) }) {
            return (Array(group.segments[idx...]), 0)
        }
        return (group.segments, 0)
    }

    func continueEntries(from entries: [NativeCatalogEntry]) -> [(NativeCatalogEntry, Int, Double?)] {
        entries.compactMap { entry in
            switch entry {
            case .single(let item, _, _, _, let dur):
                let pos = resumeSeconds(for: item.id)
                guard pos >= 3 else { return nil }
                return (entry, pos, progressFraction(for: item.id, fallbackDuration: dur))
            case .collection(let group):
                let anyPartial = group.segments.contains { resumeSeconds(for: $0.id) >= 3 }
                guard anyPartial else { return nil }
                let target = resumeTarget(for: group)
                let firstItem = target.items.first ?? group.segments[0]
                return (entry, target.positionSeconds, progressFraction(for: firstItem.id, fallbackDuration: firstItem.durationSeconds))
            }
        }.sorted { lhs, rhs in
            let lDate = lhs.0.allItems.compactMap { records[$0.id]?.updatedAt }.max() ?? .distantPast
            let rDate = rhs.0.allItems.compactMap { records[$0.id]?.updatedAt }.max() ?? .distantPast
            return lDate > rDate
        }
    }

    private mutating func pruneIfNeeded() {
        guard records.count > Self.maxEntries else { return }
        let sorted = records.sorted { $0.value.updatedAt < $1.value.updatedAt }
        for (k, _) in sorted.prefix(records.count - Self.maxEntries) {
            records.removeValue(forKey: k)
        }
    }

    private func persist() {
        guard let fileURL else { return }
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(records)
            try data.write(to: fileURL, options: .atomic)
        } catch { }
    }
}
