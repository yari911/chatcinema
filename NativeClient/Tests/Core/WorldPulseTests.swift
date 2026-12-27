import XCTest
@testable import NativeCore

final class WorldPulseTests: XCTestCase {
    func testSpherePointCardinalCoordinates() {
        let origin = WorldPulseMath.spherePoint(latDeg: 0, lonDeg: 0, radius: 2.0)
        XCTAssertEqual(origin.x, 0.0, accuracy: 1e-6)
        XCTAssertEqual(origin.y, 0.0, accuracy: 1e-6)
        XCTAssertEqual(origin.z, 2.0, accuracy: 1e-6)

        let north = WorldPulseMath.spherePoint(latDeg: 90, lonDeg: 0, radius: 1.5)
        XCTAssertEqual(north.y, 1.5, accuracy: 1e-6)
        XCTAssertEqual(sqrt(north.x * north.x + north.z * north.z), 0.0, accuracy: 1e-6)

        let east = WorldPulseMath.spherePoint(latDeg: 0, lonDeg: 90, radius: 1.0)
        XCTAssertEqual(east.x, 1.0, accuracy: 1e-6)
        XCTAssertEqual(east.y, 0.0, accuracy: 1e-6)
        XCTAssertEqual(east.z, 0.0, accuracy: 1e-6)
    }

    func testSubsolarPointUTCNoonAndSolstice() {
        var comps = DateComponents()
        comps.calendar = Calendar(identifier: .gregorian)
        comps.timeZone = TimeZone(secondsFromGMT: 0)
        comps.year = 2026
        comps.month = 6
        comps.day = 21
        comps.hour = 12
        comps.minute = 0
        let juneNoon = comps.date!
        let sp = WorldPulseMath.subsolarPoint(at: juneNoon)
        XCTAssertEqual(sp.latDeg, 23.44, accuracy: 0.6)
        XCTAssertEqual(sp.lonDeg, 0.0, accuracy: 0.5)

        let sv = WorldPulseMath.subsolarVector(at: juneNoon, radius: 2.0)
        XCTAssertEqual(sv.length, 2.0, accuracy: 1e-5)

        comps.month = 12
        comps.day = 22
        comps.hour = 6
        let decMorning = comps.date!
        let sp2 = WorldPulseMath.subsolarPoint(at: decMorning)
        XCTAssertLessThan(sp2.latDeg, -22.5)
        XCTAssertEqual(sp2.lonDeg, 90.0, accuracy: 0.5)
    }

    func testGreatCircleArcParabolicClearance() {
        let pts = WorldPulseMath.greatCircleArc(fromLat: 40.71, fromLon: -74.01, toLat: 35.68, toLon: 139.65, segments: 24, baseRadius: 1.003, maxPeakAltitude: 0.088)
        XCTAssertEqual(pts.count, 25)
        let startExpected = WorldPulseMath.spherePoint(latDeg: 40.71, lonDeg: -74.01, radius: 1.003)
        XCTAssertEqual(pts.first!.x, startExpected.x, accuracy: 1e-5)
        XCTAssertEqual(pts.first!.y, startExpected.y, accuracy: 1e-5)
        XCTAssertEqual(pts.first!.z, startExpected.z, accuracy: 1e-5)
        // Midpoint arches cleanly above the surface
        XCTAssertGreaterThan(pts[12].length, 1.03)
    }

    func testSubdivideCablePolylineStaysOnSphere() {
        let coords = [[36.76, -76.06], [43.27, -2.95]]
        let pts = WorldPulseMath.subdividePolylineOnSphere(coords: coords, radius: 1.002, maxStepDeg: 3.0)
        XCTAssertGreaterThan(pts.count, 15)
        for p in pts {
            XCTAssertEqual(p.length, 1.002, accuracy: 1e-5)
        }
    }

    func testDecodeV2LayersAndFilterModes() {
        let json = """
        {
          "ok": true,
          "stale": false,
          "updated_at": "2026-12-22T05:00:00Z",
          "macro_verdict": "BULLISH",
          "counts": {"market": 1, "aviation": 1, "natural": 1, "infra": 1},
          "total_points": 4,
          "markets": [{"symbol": "SPX", "name": "S&P 500", "price": 7350.54, "change": 0.67}],
          "points": [
            {"id": "m1", "lat": 40.7, "lon": -74.0, "category": "market", "subkind": "exchange", "severity": "low", "title": "NYC", "metric": "+0.67%"},
            {"id": "a1", "lat": 51.5, "lon": -0.1, "category": "aviation", "subkind": "airport", "severity": "high", "title": "LHR", "metric": "+50m"},
            {"id": "n1", "lat": 44.0, "lon": 147.6, "category": "natural", "subkind": "earthquake", "severity": "high", "title": "Hokkaido M7.1", "metric": "M7.1", "magnitude": 7.1},
            {"id": "c1", "lat": 26.56, "lon": 56.25, "category": "infra", "subkind": "chokepoint", "severity": "high", "title": "Hormuz", "metric": "RISK 70/100"}
          ],
          "arcs": [
            {"id": "arc-fin", "from_lat": 40.7, "from_lon": -74.0, "to_lat": 51.5, "to_lon": -0.1, "category": "finance", "severity": "low", "label": "NYC-LON"},
            {"id": "arc-mar", "from_lat": 26.56, "from_lon": 56.25, "to_lat": 12.58, "to_lon": 43.33, "category": "maritime", "severity": "high", "label": "Gulf-Bab"}
          ],
          "cables": [
            {"id": "marea", "name": "MAREA", "status": "nominal", "coordinates": [[36.76, -76.06], [43.27, -2.95]]}
          ],
          "ticker_intel": [
            {"id": "ti1", "ts": "12-22 05:00Z", "category": "strait", "severity": "high", "title": "Hormuz RED", "detail": "70/100", "lat": 26.56, "lon": 56.25},
            {"id": "ti2", "ts": "12-22 05:00Z", "category": "quake", "severity": "high", "title": "M7.1 Hokkaido", "detail": "80km", "lat": 44.0, "lon": 147.6}
          ]
        }
        """.data(using: .utf8)!
        let snap = WorldPulseParser.decode(data: json)
        XCTAssertTrue(snap.ok)
        XCTAssertFalse(snap.stale)
        XCTAssertEqual(snap.markets.first?.formattedChange, "+0.67%")
        XCTAssertEqual(snap.arcs.count, 2)
        XCTAssertEqual(snap.cables.count, 1)
        XCTAssertEqual(snap.ticker_intel.count, 2)
        XCTAssertEqual(snap.filteredPoints(for: .all).count, 4)
        XCTAssertEqual(snap.filteredPoints(for: .financeRoutes).map(\.id), ["m1", "a1", "c1"])
        XCTAssertEqual(snap.filteredPoints(for: .seismicCables).map(\.id), ["n1", "c1"])
        XCTAssertEqual(snap.filteredArcs(for: .seismicCables).map(\.id), ["arc-mar"])
        XCTAssertTrue(snap.emphasizeCables(for: .seismicCables))
        XCTAssertFalse(snap.emphasizeCables(for: .all))
    }

    func testDecodeLegacyV1PayloadBackwardCompatible() {
        let legacy = """
        {
          "ok": true,
          "stale": false,
          "updated_at": "2026-12-21T16:00:00Z",
          "macro_verdict": "BULLISH",
          "counts": {"market": 1, "aviation": 0, "natural": 0, "infra": 0},
          "total_points": 1,
          "markets": [],
          "points": [{"id": "m1", "lat": 40.7, "lon": -74.0, "category": "market", "severity": "low", "title": "NYC", "metric": "0%"}]
        }
        """.data(using: .utf8)!
        let snap = WorldPulseParser.decode(data: legacy)
        XCTAssertTrue(snap.ok)
        XCTAssertEqual(snap.points.count, 1)
        XCTAssertTrue(snap.arcs.isEmpty)
        XCTAssertTrue(snap.cables.isEmpty)
        XCTAssertTrue(snap.ticker_intel.isEmpty)
    }

    func testDecodeMalformedFallsBackGracefully() {
        let snap = WorldPulseParser.decode(data: Data("not-json".utf8))
        XCTAssertFalse(snap.ok)
        XCTAssertTrue(snap.stale)
        XCTAssertFalse(snap.points.isEmpty)
    }

    func testAutonomousWarRoomAndMysteryAtlasParser() {
        let rawWarRoom = """
        {
          "ok": true,
          "stale": false,
          "collector_mode": "mac-local-autonomous",
          "updated_at": "2026-12-22T06:30:00Z",
          "macro_verdict": "BULLISH",
          "counts": {"market": 1, "aviation": 0, "natural": 1, "infra": 1},
          "total_points": 3,
          "markets": [{"symbol": "SPX", "name": "标普500", "price": 7350.5, "change": 0.42}],
          "points": [],
          "live_news": [
            {"id": "n1", "ts": "12-22 06:20Z", "age_label": "10m 前", "source": "BBC 中文", "category": "geopolitics", "severity": "high", "title": "霍尔木兹海峡航运紧张升级", "country_flag": "🇮🇷", "location_zh": "霍尔木兹海峡", "lat": 26.56, "lon": 56.25},
            {"id": "n2", "ts": "12-22 06:15Z", "age_label": "15m 前", "source": "Google 财经", "category": "finance", "severity": "low", "title": "美债收益率小幅回落", "country_flag": "🇺🇸", "location_zh": "美国", "lat": 40.71, "lon": -74.01},
            {"id": "n3", "ts": "12-22 06:10Z", "age_label": "20m 前", "source": "Ars Technica", "category": "tech", "severity": "low", "title": "新一代芯片制程突破", "country_flag": "🌐", "location_zh": "全球", "lat": null, "lon": null}
          ],
          "chokepoints": [
            {"id": "hormuz_strait", "name": "Strait of Hormuz", "name_zh": "霍尔木兹海峡", "lat": 26.56, "lon": 56.25, "status": "red", "score": 70, "desc_zh": "全球能源咽喉", "live_note": "关联最新快讯 1 条"}
          ],
          "recent_quakes": [
            {"id": "eq-1", "place": "Japan Trench", "magnitude": 5.4, "depth_km": 32.0, "ts": "12-22 05:50Z", "age_label": "40m 前", "severity": "medium", "lat": 37.5, "lon": 143.2}
          ]
        }
        """.data(using: .utf8)!
        let wr = WorldPulseParser.decode(data: rawWarRoom)
        XCTAssertTrue(wr.ok)
        XCTAssertEqual(wr.collector_mode, "mac-local-autonomous")
        XCTAssertEqual(wr.filteredNews(for: .all).count, 3)
        XCTAssertEqual(wr.filteredNews(for: .geopolitics).map(\.id), ["n1"])
        XCTAssertEqual(wr.filteredNews(for: .finance).map(\.id), ["n2"])
        XCTAssertEqual(wr.filteredNews(for: .tech).map(\.id), ["n3"])
        XCTAssertEqual(wr.chokepoints.first?.status, "red")
        XCTAssertEqual(wr.chokepoints.first?.score, 70)
        XCTAssertEqual(wr.recent_quakes.first?.magnitude, 5.4)
        XCTAssertEqual(WorldPulseFilter.allCases.count, 3)
        XCTAssertEqual(WarRoomNewsCategory.allCases.count, 4)

        let rawAtlas = """
        {
          "ok": true,
          "stale": false,
          "updated_at": "2026-12-22T06:00:00Z",
          "counts": {"southeast_asia": 1, "japan_korea": 1, "world_folklore": 0, "uap_declassified": 0, "live_items": 1, "ley_lines": 1},
          "space_weather": {"kp": 4.33, "scale": "地磁活跃", "alert_summary": "G1 Watch", "updated_at": "2026-12-22T06:00:00Z"},
          "total_dossiers": 2,
          "ley_lines": [{"id": "ley-1", "label": "南洋走廊", "kind": "folklore", "from_lat": 13.7, "from_lon": 100.5, "to_lat": 1.39, "to_lon": 103.98}],
          "dossiers": [
            {"id": "d-sea", "region_group": "southeast_asia", "beacon_kind": "ghost", "is_live": false, "source": "Atlas", "country_flag": "🇹🇭", "location": "泰国·曼谷", "era": "1997", "threat_tier": "S级凶楼", "rating": 5, "title": "沙吞鬼楼", "taboo": "禁闯", "lat": 13.71, "lon": 100.51, "story": "第一段。\\n\\n第二段。\\n\\n第三段。", "metric": "S级凶楼"},
            {"id": "d-jp", "region_group": "japan_korea", "beacon_kind": "ghost", "is_live": false, "source": "Atlas", "country_flag": "🇯🇵", "location": "日本·东京", "era": "940", "threat_tier": "S级禁地", "rating": 5, "title": "平将门首冢", "taboo": "敬畏", "lat": 35.68, "lon": 139.76, "story": "首段。\\n\\n次段。\\n\\n末段。", "metric": "S级禁地"}
          ],
          "live_items": [
            {"id": "l-fb", "region_group": "uap_declassified", "beacon_kind": "fireball", "is_live": true, "source": "NASA", "country_flag": "☄️", "location": "太平洋", "era": "2026-12-22Z", "threat_tier": "NASA", "rating": 4, "title": "火球空爆", "taboo": "实测", "lat": 12.0, "lon": -140.0, "story": "天象。", "metric": "0.5kt"}
          ]
        }
        """.data(using: .utf8)!
        let atlas = MysteryAtlasParser.decode(data: rawAtlas)
        XCTAssertTrue(atlas.ok)
        XCTAssertEqual(atlas.filteredItems(for: .all).map(\.id), ["d-sea", "d-jp", "l-fb"])
        XCTAssertEqual(atlas.filteredItems(for: .all).first?.is_live, false)
        XCTAssertEqual(atlas.filteredItems(for: .southeastAsia).map(\.id), ["d-sea"])
        XCTAssertEqual(atlas.filteredItems(for: .japanKorea).map(\.id), ["d-jp"])
        XCTAssertEqual(atlas.filteredItems(for: .liveUapFireball).map(\.id), ["l-fb"])
        XCTAssertEqual(atlas.filteredItems(for: .liveUapFireball).first?.is_live, true)
        XCTAssertEqual(atlas.dossiers[0].storyParagraphs.count, 3)
        XCTAssertEqual(atlas.dossiers[0].starsText, "★★★★★")
        XCTAssertTrue(atlas.space_weather.badgeText.contains("4.33"))
        XCTAssertFalse(MysteryAtlasParser.decode(data: Data("bad".utf8)).ok)
    }

    func testNativeAppConfigResolutionPrecedence() {
        let fb = NativeAppConfig.resolve(
            envKey: "CHATCINEMA_EDGE_URL",
            infoKey: "ChatCinemaDefaultEdgeURL",
            configKey: "edge_base_url",
            fallback: "http://cinema-edge.local:18880",
            env: [:],
            infoDict: nil,
            configJSON: nil
        )
        XCTAssertEqual(fb, "http://cinema-edge.local:18880")

        let cfg = NativeAppConfig.resolve(
            envKey: "CHATCINEMA_EDGE_URL",
            infoKey: "ChatCinemaDefaultEdgeURL",
            configKey: "edge_base_url",
            fallback: "http://cinema-edge.local:18880",
            env: [:],
            infoDict: nil,
            configJSON: ["edge_base_url": "http://cfg.local:18880"]
        )
        XCTAssertEqual(cfg, "http://cfg.local:18880")

        let plist = NativeAppConfig.resolve(
            envKey: "CHATCINEMA_EDGE_URL",
            infoKey: "ChatCinemaDefaultEdgeURL",
            configKey: "edge_base_url",
            fallback: "http://cinema-edge.local:18880",
            env: [:],
            infoDict: ["ChatCinemaDefaultEdgeURL": "http://plist.local:18880"],
            configJSON: ["edge_base_url": "http://cfg.local:18880"]
        )
        XCTAssertEqual(plist, "http://plist.local:18880")

        let envHit = NativeAppConfig.resolve(
            envKey: "CHATCINEMA_EDGE_URL",
            infoKey: "ChatCinemaDefaultEdgeURL",
            configKey: "edge_base_url",
            fallback: "http://cinema-edge.local:18880",
            env: ["CHATCINEMA_EDGE_URL": "http://env.local:18880"],
            infoDict: ["ChatCinemaDefaultEdgeURL": "http://plist.local:18880"],
            configJSON: ["edge_base_url": "http://cfg.local:18880"]
        )
        XCTAssertEqual(envHit, "http://env.local:18880")
    }

    func testHistoryTodayParserDateCursorAndMediaURLResolution() {
        let dec22 = HistoryDateCursor(month: 12, day: 22)
        XCTAssertEqual(dec22.label, "12月22日")
        XCTAssertEqual(dec22.previousDay(), HistoryDateCursor(month: 12, day: 21))
        XCTAssertEqual(dec22.nextDay(), HistoryDateCursor(month: 12, day: 23))
        XCTAssertEqual(HistoryDateCursor(month: 12, day: 31).nextDay(), HistoryDateCursor(month: 1, day: 1))
        XCTAssertEqual(HistoryDateCursor(month: 3, day: 1).previousDay(), HistoryDateCursor(month: 2, day: 29))

        let raw = """
        {
          "ok": true,
          "stale": false,
          "month": 12,
          "day": 22,
          "date_label": "12月22日",
          "updated_at": "2026-12-22T09:00:00Z",
          "counts": {"total": 3, "with_image": 2, "with_video": 1, "ancient": 1, "east_asia": 1, "culture_sci": 1, "modern": 2},
          "chrono_arcs": [{"id": "ca-1", "from_lat": 21.65, "from_lon": 112.18, "to_lat": 52.52, "to_lon": 13.40, "category": "maritime", "severity": "high", "label": "2007 → 1989"}],
          "events": [
            {"id": "e1", "month": 12, "day": 22, "year": 2007, "year_label": "2007 年", "years_ago": 19, "category": "east_asia", "is_east_asia": true, "country_flag": "🇨🇳", "location_zh": "阳江", "lat": 21.65, "lon": 112.18, "title": "南海一号打捞", "subject_title": "南海一号", "story": "第一段。\\n\\n第二段。", "image_url": "/api/v2/media-proxy?kind=image&url=https%3A%2F%2Fupload.wikimedia.org%2Fa.jpg", "video_url": "/api/v2/media-proxy?kind=video&url=https%3A%2F%2Fupload.wikimedia.org%2Fb.mp4", "audio_url": null, "media_type": "video", "source": "Wikimedia"},
            {"id": "e2", "month": 12, "day": 22, "year": 1808, "year_label": "1808 年", "years_ago": 218, "category": "ancient", "is_east_asia": false, "country_flag": "🇦🇹", "location_zh": "维也纳", "lat": 48.20, "lon": 16.37, "title": "贝多芬第五交响曲首演", "subject_title": "贝多芬", "story": "古史乐章。", "image_url": "/api/v2/media-proxy?kind=image&url=https%3A%2F%2Fupload.wikimedia.org%2Fc.jpg", "video_url": null, "audio_url": null, "media_type": "image", "source": "Wikimedia"},
            {"id": "e3", "month": 12, "day": 22, "year": 1989, "year_label": "1989 年", "years_ago": 37, "category": "culture_sci", "is_east_asia": false, "country_flag": "🇩🇪", "location_zh": "柏林", "lat": 52.52, "lon": 13.40, "title": "科学突破事件", "subject_title": "柏林", "story": "近现代科学。", "image_url": null, "video_url": null, "audio_url": null, "media_type": "text", "source": "Wikimedia"}
          ]
        }
        """.data(using: .utf8)!
        let snap = HistoryTodayParser.decode(data: raw)
        XCTAssertTrue(snap.ok)
        XCTAssertEqual(snap.counts.with_video, 1)
        XCTAssertEqual(snap.filteredEvents(for: .all).count, 3)
        XCTAssertEqual(snap.filteredEvents(for: .eastAsia).map(\.id), ["e1"])
        XCTAssertEqual(snap.filteredEvents(for: .ancient).map(\.id), ["e2"])
        XCTAssertEqual(snap.filteredEvents(for: .cultureSci).map(\.id), ["e3"])
        XCTAssertEqual(snap.filteredEvents(for: .modern).map(\.id), ["e1", "e3"])
        XCTAssertEqual(snap.chrono_arcs.first?.asWorldPulseArc.category, "maritime")

        let edge = URL(string: "http://cinema-edge.local:18880")!
        XCTAssertEqual(
            snap.events[0].resolvedVideoURL(edgeBaseURL: edge)?.absoluteString,
            "http://cinema-edge.local:18880/api/v2/media-proxy?kind=video&url=https%3A%2F%2Fupload.wikimedia.org%2Fb.mp4"
        )
        XCTAssertEqual(snap.events[0].asWorldPulsePoint.subkind, "history_video")

        let md = MysteryDossierItem(
            id: "d-img",
            region_group: "southeast_asia",
            beacon_kind: "ghost",
            is_live: false,
            source: "Atlas",
            country_flag: "🇹🇭",
            location: "曼谷",
            era: "1997",
            threat_tier: "S",
            rating: 5,
            title: "沙吞鬼楼",
            taboo: "禁闯",
            lat: 13.71,
            lon: 100.51,
            story: "故事。",
            metric: "S",
            image_url: "/api/v2/media-proxy?kind=image&url=https%3A%2F%2Fthumb.wikimedia.org%2Fsathorn.jpg"
        )
        XCTAssertEqual(
            md.resolvedImageURL(edgeBaseURL: edge)?.absoluteString,
            "http://cinema-edge.local:18880/api/v2/media-proxy?kind=image&url=https%3A%2F%2Fthumb.wikimedia.org%2Fsathorn.jpg"
        )
        XCTAssertFalse(HistoryTodayParser.decode(data: Data("bad".utf8)).ok)
    }

    func testB23LiveTimestampCSTNew48hInterleavingAndDateRollover() {
        XCTAssertEqual(
            WorldPulseLiveTime.formatCSTLabel(isoUTC: "2026-12-25T07:45:00Z"),
            "今日 12月25日 · 更新于 15:45"
        )
        XCTAssertEqual(
            WorldPulseLiveTime.formatCSTLabel(isoUTC: "2026-12-25T07:45:00Z", explicitLabel: "今日 12月25日 · 更新于 16:05"),
            "今日 12月25日 · 更新于 16:05"
        )

        // 2026-12-24 16:05 UTC == 2026-12-25 00:05 CST (midnight rollover in UTC+8)
        let iso = ISO8601DateFormatter()
        let postMidnightCST = iso.date(from: "2026-12-24T16:05:00Z")!
        let cursor = HistoryDateCursor.today(referenceDate: postMidnightCST)
        XCTAssertEqual(cursor, HistoryDateCursor(month: 12, day: 25))
        XCTAssertEqual(cursor.monthDayKey, "12-25")
        XCTAssertEqual(HistoryDateCursor.todayYMD(referenceDate: postMidnightCST), "2026-12-25")

        let rawB23Atlas = """
        {
          "ok": true,
          "stale": false,
          "month_day": "12-25",
          "rotation_date": "2026-12-25",
          "updated_at": "2026-12-25T07:50:00Z",
          "live_timestamp_label": "今日 12月25日 · 更新于 15:50",
          "counts": {"southeast_asia": 1, "japan_korea": 1, "world_folklore": 1, "uap_declassified": 0, "live_items": 2, "ley_lines": 0},
          "space_weather": {"kp": 2.33, "scale": "地磁平稳", "alert_summary": "地球磁层当前地磁平稳（实测 Kp 2.33）· 近 24 小时无活跃磁暴警报", "updated_at": "2026-12-25T07:45:00Z"},
          "total_dossiers": 3,
          "ley_lines": [],
          "dossiers": [
            {"id": "rot-1", "region_group": "world_folklore", "beacon_kind": "ghost", "is_live": false, "source": "Atlas", "country_flag": "🇨🇳", "location": "四川·广汉", "era": "前1200年", "threat_tier": "上古谜团", "rating": 5, "title": "三星堆青铜神树", "taboo": "禁闪光", "lat": 30.99, "lon": 104.20, "story": "首段。", "metric": "上古谜团"},
            {"id": "rot-2", "region_group": "japan_korea", "beacon_kind": "ghost", "is_live": false, "source": "Atlas", "country_flag": "🇯🇵", "location": "京都·贵船", "era": "平安时代", "threat_tier": "古典咒传", "rating": 5, "title": "贵船神社丑时参拜", "taboo": "禁毁古杉", "lat": 35.13, "lon": 135.76, "story": "次段。", "metric": "古典咒传"},
            {"id": "rot-3", "region_group": "southeast_asia", "beacon_kind": "ghost", "is_live": false, "source": "Atlas", "country_flag": "🇲🇾", "location": "霹雳州", "era": "1915", "threat_tier": "南洋古堡", "rating": 4, "title": "凯利古堡", "taboo": "禁夜闯", "lat": 4.47, "lon": 101.09, "story": "末段。", "metric": "南洋古堡"}
          ],
          "live_items": [
            {"id": "new-ufo-1", "region_group": "uap_declassified", "beacon_kind": "ufo", "is_live": true, "is_new": true, "badge_label": "NEW · 今日新采", "source": "全球48h异象速报", "country_flag": "🇺🇸", "location": "阿拉斯加", "era": "今日新采 · 12-25 14:20", "threat_tier": "NEW · 今日新采", "rating": 4, "title": "费尔班克斯夜空三角形光阵目击", "taboo": "", "lat": 64.84, "lon": -147.72, "story": "48h新采。", "metric": "NEW"},
            {"id": "old-fb-2", "region_group": "uap_declassified", "beacon_kind": "fireball", "is_live": true, "is_new": false, "badge_label": "LIVE · NASA", "source": "NASA", "country_flag": "☄️", "location": "南太平洋", "era": "2026-12-18Z", "threat_tier": "NASA", "rating": 3, "title": "七日前火球记录", "taboo": "", "lat": -20.0, "lon": -130.0, "story": "旧火球。", "metric": "0.2kt"}
          ]
        }
        """.data(using: .utf8)!
        let atlas = MysteryAtlasParser.decode(data: rawB23Atlas)
        XCTAssertTrue(atlas.ok)
        XCTAssertEqual(atlas.rotation_date, "2026-12-25")
        XCTAssertEqual(atlas.displayLiveTimestamp, "今日 12月25日 · 更新于 15:50")
        // Fresh <=48h item ("new-ufo-1") is interleaved right at index 1 (#2 on opening screen), while older live item stays at the tail
        XCTAssertEqual(atlas.filteredItems(for: .all).map(\.id), ["rot-1", "new-ufo-1", "rot-2", "rot-3", "old-fb-2"])
        XCTAssertTrue(atlas.filteredItems(for: .all)[1].isNew48h)
        XCTAssertEqual(atlas.filteredItems(for: .all)[1].displayLiveBadge, "NEW · 今日新采")
        XCTAssertFalse(atlas.space_weather.alert_summary.contains("ALERT:"))
    }
}
