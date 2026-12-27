import gzip
import importlib.util
import json
import pathlib
import sys
import threading
import urllib.error
import urllib.parse
import urllib.request

SERVER_DIR = pathlib.Path(__file__).resolve().parents[1]
if str(SERVER_DIR) not in sys.path:
    sys.path.insert(0, str(SERVER_DIR))

import home_world_collector as hwc  # noqa: E402
import world_pulse_server as wps  # noqa: E402


def test_static_data_assets_loaded():
    geo = hwc.load_geography_base()
    assert len(geo["cables"]) == 29
    assert len(geo["chokepoints"]) == 13
    assert len(geo["arcs"]) == 32
    assert len(geo["aviation_hubs"]) >= 50
    assert len(geo["gazetteer"]) >= 150

    atlas = hwc.load_mystery_dossiers()
    assert len(atlas["dossiers"]) >= 115
    assert len(atlas["ley_lines"]) == 18

    cities = hwc.load_history_cities()
    assert len(cities) >= 250


def test_proxy_config_and_env_override(tmp_path, monkeypatch):
    cfg_file = tmp_path / "custom.json"
    cfg_file.write_text(
        json.dumps({"server": {"local_proxy": "http://127.0.0.1:8888", "proxy_candidates": ["http://127.0.0.1:9999"]}}),
        encoding="utf-8",
    )
    monkeypatch.setenv("CHATCINEMA_CONFIG", str(cfg_file))
    monkeypatch.delenv("CINEMA_LOCAL_PROXY", raising=False)
    monkeypatch.delenv("CINEMA_PROXY_CANDIDATES", raising=False)

    hwc._PROXY_CACHE["ts"] = None
    hwc._PROXY_CACHE["url"] = ""
    monkeypatch.setattr(hwc.time, "monotonic", lambda: 0.05)
    seen = []

    def fake_open(host, port, timeout=0.6):
        seen.append((host, port))
        return (host, port) == ("127.0.0.1", 8888)

    monkeypatch.setattr(hwc, "_tcp_open", fake_open)
    assert hwc.detect_local_proxy() == "http://127.0.0.1:8888"
    assert ("127.0.0.1", 8888) in seen


def test_parsers_and_offline_cache_fallback(tmp_path, monkeypatch):
    assert hwc._parse_clients5_response(json.dumps([["油价上涨", "en"], ["美股走高", "en"]]).encode("utf-8"), 2) == [
        "油价上涨",
        "美股走高",
    ]
    assert hwc._parse_mymemory_response(json.dumps({"responseData": {"translatedText": "市场反弹"}}).encode("utf-8")) == "市场反弹"

    sina_sample = (
        'var hq_str_int_sp500="标普指数,6643.70,38.98,0.59";\n'
        'var hq_str_hf_GC="3616.708,,3617.1,3617.5,3646.4,3610.3,14:36:11,3635.900,3635.6,0,2,1,2026-12-22,纽约黄金,0";\n'
    )
    rows = hwc._parse_sina_quotes(sina_sample)
    by_sym = {r[1]: r for r in rows}
    assert by_sym["SPX"][3] == 6643.70 and by_sym["SPX"][4] == 0.59
    assert by_sym["GOLD"][3] == 3616.71 and by_sym["GOLD"][4] == -0.53

    monkeypatch.setattr(hwc, "CACHE_DIR", tmp_path)
    monkeypatch.setattr(hwc, "_fetch_url_bytes", lambda url, timeout=6.5, max_bytes=1024 * 1024, extra_headers=None: None)
    monkeypatch.setattr(hwc, "_fetch_yahoo_markets", lambda g: ([], [], "UNKNOWN"))
    monkeypatch.setattr(hwc, "_fetch_usgs_earthquakes", lambda: [])
    monkeypatch.setattr(hwc, "_fetch_eonet_events", lambda: [])
    hwc._WP_MEM["payload"] = None
    (tmp_path / "world_pulse_cache.json").write_text(
        json.dumps({"ok": True, "stale": False, "live_news": [{"id": "n1", "title": "cached"}]}),
        encoding="utf-8",
    )
    out = hwc.collect_world_pulse()
    assert out["ok"] is True and out["stale"] is True and out["live_news"][0]["id"] == "n1"


def test_standalone_server_endpoints_gzip_and_etag(monkeypatch):
    monkeypatch.setenv("CHATCINEMA_SERVER_QUIET", "1")
    monkeypatch.setenv("CINEMA_DISABLE_BG_COLLECTOR", "1")
    fake_wp = {"ok": True, "stale": False, "collector_mode": "local-autonomous", "live_news": [{"id": f"n{i}", "title": "测试新闻标题长度填充内容"} for i in range(25)]}
    fake_ma = {"ok": True, "stale": False, "collector_mode": "local-autonomous", "total_dossiers": 91, "dossiers": [{"id": f"d{i}", "title": "怪谈卷宗测试标题内容"} for i in range(25)]}
    monkeypatch.setattr(hwc, "get_world_pulse", lambda force=False: fake_wp)
    monkeypatch.setattr(hwc, "get_mystery_atlas", lambda force=False: fake_ma)

    srv = wps.create_server("127.0.0.1", 0, enable_bg=False)
    port = srv.server_address[1]
    t = threading.Thread(target=srv.serve_forever, daemon=True)
    t.start()
    try:
        # /api/v2/status
        with urllib.request.urlopen(f"http://127.0.0.1:{port}/api/v2/status", timeout=5) as r:
            assert r.status == 200
            doc = json.loads(r.read().decode("utf-8"))
            assert doc["ok"] is True and doc["collector_mode"] == "local-autonomous"

        # /api/v2/world-pulse with gzip + ETag
        req = urllib.request.Request(f"http://127.0.0.1:{port}/api/v2/world-pulse", headers={"Accept-Encoding": "gzip"})
        with urllib.request.urlopen(req, timeout=5) as r:
            assert r.status == 200
            assert r.headers.get("Content-Encoding") == "gzip"
            etag = r.headers.get("ETag")
            assert etag
            body = json.loads(gzip.decompress(r.read()).decode("utf-8"))
            assert body["ok"] is True and len(body["live_news"]) == 25

        # Conditional 304
        req304 = urllib.request.Request(f"http://127.0.0.1:{port}/api/v2/world-pulse", headers={"If-None-Match": etag})
        try:
            urllib.request.urlopen(req304, timeout=5)
            raise AssertionError("Expected HTTP 304")
        except urllib.error.HTTPError as e:
            assert e.code == 304

        # /api/v2/mystery-atlas
        with urllib.request.urlopen(f"http://127.0.0.1:{port}/api/v2/mystery-atlas", timeout=5) as r:
            assert r.status == 200
            body_ma = json.loads(r.read().decode("utf-8"))
            assert body_ma["total_dossiers"] == 91
    finally:
        srv.shutdown()
        srv.server_close()
        t.join(timeout=2)


def test_history_today_and_media_proxy_range_ssrf(tmp_path, monkeypatch):
    monkeypatch.setenv("CHATCINEMA_SERVER_QUIET", "1")
    monkeypatch.setenv("CINEMA_DISABLE_BG_COLLECTOR", "1")
    sample_mp4 = tmp_path / "sample.mp4"
    sample_mp4.write_bytes(b"\x00\x00\x00\x18ftypmp42" + b"A" * 2048)

    fake_ht = {
        "ok": True,
        "stale": False,
        "month": 12,
        "day": 22,
        "date_label": "12月22日",
        "counts": {"total": 1, "with_image": 1, "with_video": 1, "ancient": 0, "east_asia": 1, "culture_sci": 0, "modern": 1},
        "chrono_arcs": [],
        "events": [{"id": "ht-1", "title": "测试史事", "video_url": "/api/v2/media-proxy?kind=video&url=https%3A%2F%2Fupload.wikimedia.org%2Ftest.mp4"}],
    }
    monkeypatch.setattr(hwc, "get_history_today", lambda month=None, day=None, force=False: fake_ht)

    def fake_fetch(url, kind="image", allow_transcode=True):
        hwc.validate_media_proxy_url(url)
        return sample_mp4, "video/mp4"

    monkeypatch.setattr(hwc, "fetch_or_cache_media", fake_fetch)

    srv = wps.create_server("127.0.0.1", 0, enable_bg=False)
    port = srv.server_address[1]
    t = threading.Thread(target=srv.serve_forever, daemon=True)
    t.start()
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{port}/api/v2/history-today?month=12&day=22", timeout=5) as r:
            assert r.status == 200
            doc = json.loads(r.read().decode("utf-8"))
            assert doc["date_label"] == "12月22日" and doc["counts"]["with_video"] == 1

        # SSRF block
        for bad_url in ("https://127.0.0.1/secret", "https://wikimedia.org.evil.com/x.jpg", "http://localhost/a.png"):
            q = urllib.parse.quote(bad_url, safe="")
            try:
                urllib.request.urlopen(f"http://127.0.0.1:{port}/api/v2/media-proxy?kind=image&url={q}", timeout=5)
                raise AssertionError(f"Expected 403 for {bad_url}")
            except urllib.error.HTTPError as e:
                assert e.code == 403

        # HEAD + Range 206
        good_q = urllib.parse.quote("https://upload.wikimedia.org/wikipedia/commons/sample.mp4", safe="")
        media_url = f"http://127.0.0.1:{port}/api/v2/media-proxy?kind=video&url={good_q}"
        req_head = urllib.request.Request(media_url, method="HEAD")
        with urllib.request.urlopen(req_head, timeout=5) as r:
            assert r.status == 200
            assert r.headers.get("Accept-Ranges") == "bytes"
            assert int(r.headers.get("Content-Length") or 0) == sample_mp4.stat().st_size

        req_rng = urllib.request.Request(media_url, headers={"Range": "bytes=0-127"})
        with urllib.request.urlopen(req_rng, timeout=5) as r:
            assert r.status == 206
            assert r.headers.get("Content-Type") == "video/mp4"
            assert r.headers.get("Content-Range", "").startswith("bytes 0-127/")
            chunk = r.read()
            assert len(chunk) == 128
    finally:
        srv.shutdown()
        srv.server_close()
        t.join(timeout=2)


def test_strict_historical_video_matching(tmp_path, monkeypatch):
    monkeypatch.setattr(hwc, "CACHE_DIR", tmp_path)
    monkeypatch.setattr(hwc, "MEDIA_CACHE_DIR", tmp_path / "media")
    fake_mp4 = tmp_path / "media" / "vid-test.mp4"
    fake_mp4.parent.mkdir(parents=True, exist_ok=True)
    fake_mp4.write_bytes(b"\x00\x00\x00\x18ftypmp42" + b"0" * 16000)

    fake_zh = {
        "selected": [
            {
                "year": 2018,
                "text": "喀拉喀托火山部分塌陷引发海啸。",
                "pages": [{"titles": {"normalized": "喀拉喀托火山"}, "coordinates": {"lat": -6.1, "lon": 105.4}}],
            },
            {
                "year": 1989,
                "text": "柏林勃兰登堡门重新开放。",
                "pages": [{"titles": {"normalized": "勃兰登堡门"}, "wikibase_item": "Q82425", "coordinates": {"lat": 52.52, "lon": 13.38}}],
            },
            {
                "year": 1968,
                "text": "阿波罗8号完成绕月飞行任务。",
                "pages": [{"titles": {"normalized": "阿波罗8号"}, "wikibase_item": "Q178871", "coordinates": {"lat": 28.57, "lon": -80.65}}],
            },
        ]
    }
    monkeypatch.setattr(hwc, "_fetch_wiki_json", lambda url, timeout=9.0, max_bytes=4 * 1024 * 1024: fake_zh if "/zh.wikipedia.org/" in url and "/selected/" in url else {})
    monkeypatch.setattr(hwc, "fetch_or_cache_media", lambda url, kind="image", allow_transcode=True: (fake_mp4, "video/mp4"))
    monkeypatch.setattr(hwc, "translate_titles_zh", lambda titles, timeout=5.5: {})

    snap = hwc.collect_history_today(12, 22)
    by_yr = {ev["year"]: ev for ev in snap["events"]}
    assert by_yr[2018]["video_url"] is None
    assert "Easter_Eurpoean_revolution_1989" in by_yr[1989]["video_url"]
    assert "Apollo_15_launch" in by_yr[1968]["video_url"]


def test_geolocate_longest_keyword_and_denoised_live(tmp_path, monkeypatch):
    cities = hwc.load_history_cities()
    _, _, flag_ro, loc_ro = hwc.geolocate_text("1989年罗马尼亚革命", cities, "ro")
    assert flag_ro == "🇷🇴" and loc_ro == "罗马尼亚·布加勒斯特"
    _, _, flag_id, loc_id = hwc.geolocate_text("印度尼西亚海啸", cities, "id")
    assert flag_id == "🇮🇩" and loc_id == "印尼·雅加达"
    lat_uk, _, _, _ = hwc.geolocate_text("Ukraine talks", [["uk", 51.5, -0.1, "🇬🇧", "英国"]], "uk")
    assert lat_uk is None

    monkeypatch.setattr(hwc, "CACHE_DIR", tmp_path)
    rss = (
        b'<?xml version="1.0"?><rss><channel><item>'
        b"<title>Silent light over mountains</title>"
        b"<description>Seen for three minutes before vanishing.</description>"
        b"<pubDate>Tue, 22 Dec 2026 09:00:00 GMT</pubDate>"
        b"</item></channel></rss>"
    )
    monkeypatch.setattr(hwc, "_fetch_url_bytes", lambda url, timeout=6.5, max_bytes=384 * 1024, extra_headers=None: rss if "rss" in url or "feed" in url else None)
    monkeypatch.setattr(hwc, "translate_titles_zh", lambda texts, timeout=5.0: {t: f"译：{t[:10]}" for t in texts})
    monkeypatch.setattr(hwc, "_resolve_mystery_landmark_images", lambda dossiers: {})
    snap = hwc.collect_mystery_atlas()
    for it in snap["live_items"]:
        assert it["taboo"] == ""
        assert "本地直采" not in it["story"]
        assert "原题：" not in it["story"]



def test_history_title_subject_before_extract():
    cities = hwc.load_history_cities()
    for title, subject, summary, label in [
        ("乌克兰开发者发布新项目", "", "俄罗斯圣彼得堡的团队参加", "乌克兰·基辅"),
        ("烏克蘭遊戲開發商在巴赫姆特戰役時被殺。聖彼得堡另有事件。", "巴赫穆特戰役", "俄罗斯", "乌克兰·基辅"),
        ("开发者发布新项目", "Ukraine", "俄罗斯圣彼得堡", "乌克兰·基辅"),
        ("罗马尼亚革命", "", "圣彼得堡", "罗马尼亚·布加勒斯特"),
        ("柏林勃兰登堡门", "", "都柏林", "德国·柏林"),
        ("印尼", "", "印度尼西亚", "印尼·雅加达"),
        ("印尼巽他海峡", "", "柏林", "印尼·巽他海峡"),
        ("未知事件", "", "柏林", "德国·柏林"),
    ]:
        lat, lon, _, loc = hwc.geolocate_text(title, cities, "reg", subject=subject, summary=summary)
        assert loc == label
        if label == "乌克兰·基辅":
            assert abs(lat - 50.4501) < .33 and abs(lon - 30.5234) < .33
    assert hwc.geolocate_text("Ukraine", [["uk", 51, 0, "GB", "London"]], "reg")[0] is None


def test_history_pin_stays_with_title_over_foreign_coordinates(tmp_path, monkeypatch):
    monkeypatch.setattr(hwc, "CACHE_DIR", tmp_path)
    monkeypatch.setattr(hwc, "_HISTORY_MEM", {})
    monkeypatch.setattr(hwc, "ensure_background_daemon", lambda: None)
    stale = {"events": [{"location_zh": "俄罗斯·圣彼得堡"}]}
    hwc._history_cache_path(12, 23).write_text(json.dumps(stale))
    fixture = {"selected": [{"year": 2013, "text": "乌克兰开发者发布全新通讯软件。",
        "pages": [{"title": "软件开发", "extract": "俄罗斯圣彼得堡的案例",
                   "coordinates": {"lat": 59.93, "lon": 30.34}}]}]}
    monkeypatch.setattr(hwc, "_fetch_wiki_json", lambda url, **kw: fixture if "/zh.wikipedia.org/" in url and "/selected/" in url else {})
    monkeypatch.setattr(hwc, "translate_titles_zh", lambda *a, **kw: {})
    monkeypatch.setattr(hwc, "fetch_or_cache_media", lambda *a, **kw: (None, ""))
    doc = hwc.get_history_today(12, 23)
    assert doc["geo_policy"] == "title-first-v1"
    ev = doc["events"][0]
    assert ev["location_zh"] == "乌克兰·基辅" and ev["country_flag"] == "🇺🇦"
    assert 50 < ev["lat"] < 51 and 30 < ev["lon"] < 31


def test_b23_force_param_daily_rotation_and_expired_noaa_cleanup(monkeypatch):
    monkeypatch.setenv("CHATCINEMA_SERVER_QUIET", "1")
    monkeypatch.setenv("CINEMA_DISABLE_BG_COLLECTOR", "1")
    seen_force = []

    def fake_wp(force=False):
        seen_force.append(("wp", force))
        return {"ok": True, "stale": False, "month_day": "12-25", "live_timestamp_label": "今日 12月25日 · 更新于 15:55", "live_news": []}

    def fake_ma(force=False):
        seen_force.append(("ma", force))
        return {"ok": True, "stale": False, "rotation_date": "2026-12-25", "total_dossiers": 116, "dossiers": [], "live_items": []}

    def fake_ht(month=None, day=None, force=False):
        seen_force.append(("ht", month, day, force))
        return {"ok": True, "stale": False, "month": 12, "day": 25, "month_day": "12-25", "date_label": "12月25日", "counts": {"total": 25}, "chrono_arcs": [], "events": []}

    monkeypatch.setattr(hwc, "get_world_pulse", fake_wp)
    monkeypatch.setattr(hwc, "get_mystery_atlas", fake_ma)
    monkeypatch.setattr(hwc, "get_history_today", fake_ht)

    srv = wps.create_server("127.0.0.1", 0, enable_bg=False)
    port = srv.server_address[1]
    t = threading.Thread(target=srv.serve_forever, daemon=True)
    t.start()
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{port}/api/v2/world-pulse?force=1", timeout=5) as r:
            assert r.status == 200
        with urllib.request.urlopen(f"http://127.0.0.1:{port}/api/v2/mystery-atlas?force=1", timeout=5) as r:
            assert r.status == 200
        with urllib.request.urlopen(f"http://127.0.0.1:{port}/api/v2/history-today?month=12&day=25&force=1", timeout=5) as r:
            assert r.status == 200
        assert ("wp", True) in seen_force
        assert ("ma", True) in seen_force
        assert ("ht", 12, 25, True) in seen_force
    finally:
        srv.shutdown()
        srv.server_close()
        t.join(timeout=2)
