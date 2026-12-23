#!/usr/bin/env python3
"""Fully autonomous local-LAN World Pulse, Mystery Atlas & History-Today collector for ChatCinema.

Pure Python 3.9+ standard library only (zero Docker, Redis, Chromium, or LLM).
- Zero runtime dependency on any office host.
- Config-driven proxy detection (CINEMA_LOCAL_PROXY -> Config local_proxy -> proxy_candidates -> direct).
- Direct-first for .gov / direct market APIs; proxy-first for international news & translation.
- Background daemon sleeps refresh_interval_sec (default 720s) between lightweight refresh cycles (~0.0% idle CPU).
- Atomic 0600 JSON snapshots stored under HOME_COLLECTOR_CACHE_DIR or ~/.cache/chatcinema/world-pulse/.
"""
from __future__ import annotations

import concurrent.futures
import datetime as dt
import email.utils
import hashlib
import html
import gzip
import ipaddress
import json
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess
import tempfile
import threading
import time
from typing import Any, Dict, List, Optional, Tuple
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET

REPO_ROOT = Path(__file__).resolve().parent.parent


def load_runtime_config() -> Dict[str, Any]:
    candidates: List[Path] = []
    env_cfg = os.environ.get("CHATCINEMA_CONFIG", "").strip()
    if env_cfg:
        candidates.append(Path(env_cfg))
    candidates.append(REPO_ROOT / "Config" / "local.config.json")
    candidates.append(REPO_ROOT / "Config" / "example.config.json")
    for p in candidates:
        if p.is_file():
            try:
                doc = json.loads(p.read_text(encoding="utf-8"))
                if isinstance(doc, dict):
                    return doc
            except (OSError, ValueError):
                continue
    return {}


_RUNTIME_CFG = load_runtime_config()
_SERVER_CFG = _RUNTIME_CFG.get("server") if isinstance(_RUNTIME_CFG.get("server"), dict) else {}

REFRESH_INTERVAL_SEC = int(
    os.environ.get("HOME_COLLECTOR_INTERVAL_SEC")
    or _SERVER_CFG.get("refresh_interval_sec")
    or 720
)
DATA_DIR = Path(os.environ.get("HOME_COLLECTOR_DATA_DIR", str(Path(__file__).resolve().parent / "data")))
CACHE_DIR = Path(
    os.environ.get(
        "HOME_COLLECTOR_CACHE_DIR",
        str(Path.home() / ".cache" / "chatcinema" / "world-pulse"),
    )
)

UA_BROWSER = (
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
    "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
)

DIRECT_FIRST_SUFFIXES = (".usgs.gov", ".nasa.gov", ".noaa.gov", ".sinajs.cn", ".gtimg.cn")

_TAG_RE = re.compile(r"<[^>]+>")
_WS_RE = re.compile(r"\s+")
_MAG_RE = re.compile(r"Magnitude\s+([0-9]+(?:\.[0-9]+)?)", re.I)
_DEPTH_RE = re.compile(r"Depth\s*:\s*([0-9]+(?:\.[0-9]+)?)\s*km", re.I)
_CJK_RE = re.compile(r"[\u4e00-\u9fff]")

_PROXY_LOCK = threading.Lock()
_PROXY_CACHE: Dict[str, Any] = {"ts": None, "url": ""}

_TR_LOCK = threading.Lock()
_TR_CACHE: Dict[str, str] = {}
_TR_CACHE_MAX = 512

_WP_LOCK = threading.Lock()
_WP_MEM: Dict[str, Any] = {"ts": 0.0, "payload": None}

_MA_LOCK = threading.Lock()
_MA_MEM: Dict[str, Any] = {"ts": 0.0, "payload": None}

_DAEMON_LOCK = threading.Lock()
_DAEMON_STARTED = False

_GEO_CACHE: Dict[str, Any] = {"path": "", "doc": None}
_DOSSIER_CACHE: Dict[str, Any] = {"path": "", "doc": None}

_YAHOO_SYMBOLS = (
    "^GSPC", "^IXIC", "^DJI", "^N225", "^HSI", "000001.SS",
    "^TWII", "^KS11", "^FTSE", "^GDAXI", "GC=F", "CL=F", "BZ=F", "BTC-USD",
)

_NEWS_FEEDS: List[Tuple[str, str, str, bool, int]] = [
    ("BBC 中文", "https://feeds.bbci.co.uk/zhongwen/simp/rss.xml", "geopolitics", True, 9),
    ("DW 中文", "https://rss.dw.com/xml/rss-chi-all", "geopolitics", True, 8),
    ("Google 国际", "https://news.google.com/rss/headlines/section/topic/WORLD?hl=zh-CN&gl=CN&ceid=CN:zh-Hans", "global", True, 8),
    ("Google 财经", "https://news.google.com/rss/headlines/section/topic/BUSINESS?hl=zh-TW&gl=TW&ceid=TW:zh-Hant", "finance", True, 8),
    ("Google 科技", "https://news.google.com/rss/headlines/section/topic/TECHNOLOGY?hl=zh-TW&gl=TW&ceid=TW:zh-Hant", "tech", True, 8),
    ("BBC World", "https://feeds.bbci.co.uk/news/world/rss.xml", "geopolitics", False, 6),
    ("BBC 财经", "https://feeds.bbci.co.uk/news/business/rss.xml", "finance", False, 5),
    ("BBC 科技", "https://feeds.bbci.co.uk/news/technology/rss.xml", "tech", False, 5),
    ("CNBC World", "https://search.cnbc.com/rs/search/combinedcms/view.xml?partnerId=wrss01&id=100727362", "finance", False, 5),
    ("Ars Technica", "https://feeds.arstechnica.com/arstechnica/index", "tech", False, 5),
]

_MYSTERY_RSS_FEEDS: List[Tuple[str, str, str, bool, int]] = [
    ("Google News UFO", "https://news.google.com/rss/search?q=UFO+OR+UAP+sighting+when:14d&hl=en-US&gl=US&ceid=US:en", "ufo", False, 5),
    ("Google News 灵异", "https://news.google.com/rss/search?q=haunted+OR+ghost+sighting+OR+paranormal+when:30d&hl=en-US&gl=US&ceid=US:en", "ghost", False, 4),
    ("Google News 神秘异象", "https://news.google.com/rss/search?q=mysterious+lights+sky+OR+fireball+sighting+when:14d&hl=en-US&gl=US&ceid=US:en", "ufo", False, 3),
    ("华语异闻快讯", "https://news.google.com/rss/search?q=%E7%81%B5%E5%BC%82+OR+UFO+OR+%E4%B8%8D%E6%98%8E%E9%A3%9E%E8%A1%8C%E7%89%A9+OR+%E6%80%AA%E8%B0%88&hl=zh-TW&gl=TW&ceid=TW:zh-Hant", "ufo", True, 5),
    ("日本异闻速报", "https://news.google.com/rss/search?q=%E5%BF%83%E9%9C%8A+OR+UFO+%E7%9B%AE%E6%92%83+when:30d&hl=ja&gl=JP&ceid=JP:ja", "ghost", False, 2),
]

_NOISE_WORDS = (
    "open source blog", "ghost.org", "newsletter", "ghostwriting",
    "call of duty", "ghost recon", "wikipedia", "dictionary",
    "merriam-webster", "cambridge", "gmail", "swedish band", "1995 film",
)

_GEO_KWS = (
    "war", "strike", "missile", "military", "nato", "ukraine", "russia", "iran", "israel", "gaza",
    "lebanon", "syria", "yemen", "houthi", "red sea", "hormuz", "strait", "taiwan", "sanction",
    "战争", "冲突", "导弹", "军事", "军方", "北约", "乌克兰", "俄军", "俄罗斯", "伊朗", "以色列", "加沙",
    "黎巴嫩", "叙利亚", "也门", "胡塞", "红海", "霍尔木兹", "海峡", "台海", "制裁", "袭击", "停火", "峰会",
)
_FIN_KWS = (
    "fed", "rate", "inflation", "stock", "market", "dow", "nasdaq", "s&p", "oil", "gold", "tariff",
    "economy", "gdp", "bank", "treasury", "dollar", "bitcoin", "crypto", "earnings", "bond",
    "美联储", "联准会", "利率", "降息", "加息", "通胀", "股市", "美股", "原油", "油价", "黄金", "关税",
    "经济", "央行", "美元", "比特币", "财报", "债券", "汇率", "大宗", "基金", "港股", "a股", "日经",
)
_TECH_KWS = (
    "ai ", "openai", "nvidia", "chip", "semiconductor", "apple", "microsoft", "google", "meta",
    "spacex", "rocket", "quantum", "robot", "cyber", "hack", "software", "iphone", "cloud",
    "人工智能", "芯片", "半导体", "英伟达", "辉达", "苹果", "微软", "谷歌", "太空", "火箭", "量子",
    "机器人", "黑客", "网安", "大模型", "科技", "航天", "算力", "ai",
)
_ALERT_KWS = (
    "breaking", "urgent", "strike", "missile", "attack", "crash", "explosion", "earthquake",
    "突发", "袭击", "导弹", "爆炸", "地震", "警告", "危急", "暴跌", "飙升", "中断", "停航", "封锁",
)


def _data_file(filename: str) -> Path:
    candidates = [
        DATA_DIR / filename,
        Path(__file__).resolve().parent / "data" / filename,
        REPO_ROOT / "data" / filename,
    ]
    for p in candidates:
        if p.is_file():
            return p
    return candidates[0]


def load_geography_base() -> Dict[str, Any]:
    p = _data_file("world_geography_base.json")
    sp = str(p)
    if _GEO_CACHE["path"] == sp and _GEO_CACHE["doc"] is not None:
        return _GEO_CACHE["doc"]
    if p.is_file():
        try:
            doc = json.loads(p.read_text(encoding="utf-8"))
            if isinstance(doc, dict):
                _GEO_CACHE["path"] = sp
                _GEO_CACHE["doc"] = doc
                return doc
        except (OSError, ValueError):
            pass
    return {
        "watch_cable_ids": [],
        "ticker_order": list(_YAHOO_SYMBOLS),
        "market_hubs": {},
        "chokepoints": [],
        "arcs": [],
        "cables": [],
        "aviation_hubs": [],
        "gazetteer": [],
    }


def load_mystery_dossiers() -> Dict[str, Any]:
    p = _data_file("mystery_atlas_dossiers.json")
    sp = str(p)
    if _DOSSIER_CACHE["path"] == sp and _DOSSIER_CACHE["doc"] is not None:
        return _DOSSIER_CACHE["doc"]
    if p.is_file():
        try:
            doc = json.loads(p.read_text(encoding="utf-8"))
            if isinstance(doc, dict) and isinstance(doc.get("dossiers"), list):
                _DOSSIER_CACHE["path"] = sp
                _DOSSIER_CACHE["doc"] = doc
                return doc
        except (OSError, ValueError):
            pass
    return {"counts": {}, "total_dossiers": 0, "ley_lines": [], "dossiers": []}


def _tcp_open(host: str, port: int, timeout: float = 0.6) -> bool:
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.settimeout(timeout)
    try:
        s.connect((host, port))
        return True
    except OSError:
        return False
    finally:
        s.close()


def detect_local_proxy() -> str:
    now = time.monotonic()
    with _PROXY_LOCK:
        cached_ts = _PROXY_CACHE["ts"]
        if cached_ts is not None and (now - float(cached_ts)) < 300.0:
            return str(_PROXY_CACHE["url"])
    cfg = load_runtime_config()
    scfg = cfg.get("server") if isinstance(cfg.get("server"), dict) else {}
    explicit = (os.environ.get("CINEMA_LOCAL_PROXY") or str(scfg.get("local_proxy") or "")).strip()
    candidates: List[str] = []
    if explicit:
        candidates.append(explicit)
    env_cands = os.environ.get("CINEMA_PROXY_CANDIDATES", "").strip()
    if env_cands:
        candidates.extend([c.strip() for c in env_cands.split(",") if c.strip()])
    elif isinstance(scfg.get("proxy_candidates"), list):
        candidates.extend([str(c).strip() for c in scfg["proxy_candidates"] if str(c).strip()])
    else:
        candidates.extend(["http://127.0.0.1:7893", "http://127.0.0.1:7890"])
    chosen = ""
    for cand in candidates:
        parsed = urllib.parse.urlsplit(cand)
        if parsed.hostname and parsed.port and _tcp_open(parsed.hostname, parsed.port):
            chosen = cand
            break
    with _PROXY_LOCK:
        _PROXY_CACHE["ts"] = time.monotonic()
        _PROXY_CACHE["url"] = chosen
    return chosen


def _fetch_url_bytes(
    url: str,
    timeout: float = 6.5,
    max_bytes: int = 1024 * 1024,
    extra_headers: Optional[Dict[str, str]] = None,
) -> Optional[bytes]:
    parsed = urllib.parse.urlsplit(url)
    host = (parsed.hostname or "").lower()
    direct_first = any(host == s.lstrip(".") or host.endswith(s) for s in DIRECT_FIRST_SUFFIXES)
    proxy_url = detect_local_proxy()

    modes: List[Optional[str]]
    if direct_first:
        modes = [None, proxy_url] if proxy_url else [None]
    else:
        modes = [proxy_url, None] if proxy_url else [None]

    hdrs = {"User-Agent": UA_BROWSER, "Accept": "*/*"}
    if extra_headers:
        hdrs.update(extra_headers)

    for prx in modes:
        try:
            handler = urllib.request.ProxyHandler({"http": prx, "https": prx} if prx else {})
            opener = urllib.request.build_opener(handler)
            req = urllib.request.Request(url, headers=hdrs)
            with opener.open(req, timeout=timeout) as resp:
                if getattr(resp, "status", 200) != 200:
                    continue
                return resp.read(max_bytes)
        except Exception:
            continue
    return None


def _strip_html(s: str) -> str:
    return _WS_RE.sub(" ", html.unescape(_TAG_RE.sub(" ", s or ""))).strip()


def _parse_pub_ms(pub_str: str) -> int:
    if not pub_str:
        return 0
    try:
        parsed = email.utils.parsedate_to_datetime(pub_str)
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=dt.timezone.utc)
        return int(parsed.timestamp() * 1000)
    except Exception:
        pass
    try:
        iso = pub_str.replace("Z", "+00:00")
        parsed = dt.datetime.fromisoformat(iso)
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=dt.timezone.utc)
        return int(parsed.timestamp() * 1000)
    except Exception:
        return 0


def _age_label(ts_ms: int, now_ms: int) -> str:
    if ts_ms <= 0:
        return "刚刚"
    diff_sec = max(0, int((now_ms - ts_ms) / 1000))
    if diff_sec < 120:
        return "刚刚"
    if diff_sec < 3600:
        return f"{diff_sec // 60}m 前"
    if diff_sec < 86400:
        return f"{diff_sec // 3600}h 前"
    return f"{diff_sec // 86400}d 前"


def _iso_short(ts_ms: int) -> str:
    if ts_ms > 1_000_000_000_000:
        try:
            return dt.datetime.fromtimestamp(ts_ms / 1000.0, tz=dt.timezone.utc).strftime("%m-%d %H:%MZ")
        except (OSError, ValueError):
            pass
    return ""


def _needs_zh_translation(text: str) -> bool:
    if not text:
        return False
    cjk = len(_CJK_RE.findall(text))
    return cjk < max(2, len(text) // 6)


def _parse_gtx_response(raw: bytes, expected_count: int) -> List[str]:
    try:
        doc = json.loads(raw.decode("utf-8", errors="replace"))
        if not isinstance(doc, list) or not doc or not isinstance(doc[0], list):
            return []
        joined = "".join(str(seg[0]) for seg in doc[0] if isinstance(seg, list) and seg and seg[0] is not None)
        lines = [ln.strip() for ln in joined.splitlines()]
        if len(lines) == expected_count:
            return lines
        return [ln for ln in lines if ln][:expected_count]
    except Exception:
        return []


def _parse_clients5_response(raw: bytes, expected_count: int) -> List[str]:
    try:
        doc = json.loads(raw.decode("utf-8", errors="replace"))
        if not isinstance(doc, list):
            return []
        out: List[str] = []
        for item in doc:
            if isinstance(item, list) and item and isinstance(item[0], str):
                out.append(item[0].strip())
            elif isinstance(item, str):
                out.append(item.strip())
        if len(out) == expected_count:
            return out
        return out[:expected_count]
    except Exception:
        return []


def _parse_mymemory_response(raw: bytes) -> str:
    try:
        doc = json.loads(raw.decode("utf-8", errors="replace"))
        txt = ((doc.get("responseData") or {}).get("translatedText") or "").strip()
        return txt
    except Exception:
        return ""


def translate_titles_zh(titles: List[str], timeout: float = 5.0) -> Dict[str, str]:
    """Batch-translate non-Chinese titles via free key-less endpoints with LRU cache and fallback."""
    result: Dict[str, str] = {}
    todo: List[str] = []
    seen = set()
    with _TR_LOCK:
        for t in titles:
            clean = _WS_RE.sub(" ", (t or "").replace("\n", " ")).strip()
            if not clean or clean in seen:
                continue
            seen.add(clean)
            if not _needs_zh_translation(clean):
                result[clean] = clean
            elif clean in _TR_CACHE:
                result[clean] = _TR_CACHE[clean]
            else:
                todo.append(clean)

    for start in range(0, min(len(todo), 48), 10):
        chunk = todo[start : start + 10]
        qs = "&".join("q=" + urllib.parse.quote(item) for item in chunk)
        url = "https://clients5.google.com/translate_a/t?client=dict-chrome-ex&sl=auto&tl=zh-CN&" + qs
        raw = _fetch_url_bytes(url, timeout=timeout, max_bytes=131072)
        lines = _parse_clients5_response(raw, len(chunk)) if raw else []
        if len(lines) != len(chunk):
            # Secondary fallback: MyMemory (bounded to keep refresh cycle fast)
            for orig in chunk[:4]:
                m_url = (
                    "https://api.mymemory.translated.net/get?langpair=en|zh-CN&q="
                    + urllib.parse.quote(orig[:200])
                )
                m_raw = _fetch_url_bytes(m_url, timeout=timeout, max_bytes=32768)
                zh = _parse_mymemory_response(m_raw) if m_raw else ""
                if zh:
                    with _TR_LOCK:
                        if len(_TR_CACHE) >= _TR_CACHE_MAX:
                            _TR_CACHE.clear()
                        _TR_CACHE[orig] = zh
                    result[orig] = zh
            continue
        with _TR_LOCK:
            for orig, zh in zip(chunk, lines):
                zh_clean = zh.strip() or orig
                result[orig] = zh_clean
                if len(_TR_CACHE) >= _TR_CACHE_MAX:
                    _TR_CACHE.clear()
                _TR_CACHE[orig] = zh_clean
    return result


def _jitter(seed_text: str, scale: float = 0.45) -> Tuple[float, float]:
    h = hashlib.sha256(seed_text.encode("utf-8", errors="ignore")).digest()
    dlat = ((h[0] / 255.0) - 0.5) * 2.0 * scale
    dlon = ((h[1] / 255.0) - 0.5) * 2.0 * scale
    return round(dlat, 3), round(dlon, 3)


def geolocate_text(text: str, gazetteer: List[Any], seed: str, fallback: Optional[Tuple[float, float, str, str]] = None, *, subject: str = "", summary: str = "") -> Tuple[Optional[float], Optional[float], str, str]:
    ordered = sorted(
        (e for e in gazetteer if isinstance(e, list) and len(e) >= 5 and str(e[0]).strip()),
        key=lambda e: -len(str(e[0]).strip()),
    )
    # Rank fields first. A longer place name in an extract cannot steal the pin.
    # Wiki events can concatenate multiple incidents. Split only history
    # subjects; retain the original whole-field behavior for news and maps.
    fields = (text, subject, summary)
    if subject or summary:
        headline, _, rest = (text or "").partition("。")
        lead = re.split(r"(?<=.)(?:在|於|于)(?=.{2})", headline, maxsplit=1)[0]
        fields = (lead, headline, subject, rest, summary)
    for field in fields:
        if not field:
            continue
        low = field.lower()
        for entry in ordered:
            kw = str(entry[0]).strip().lower()
            if not kw:
                continue
            if re.fullmatch(r"[a-z0-9 .'-]+", kw):
                matched = re.search(r"(?<![a-z0-9])" + re.escape(kw) + r"(?![a-z0-9])", low) is not None
            else:
                matched = kw in low
            if matched:
                dlat, dlon = _jitter(seed, 0.32)
                lat = round(max(-82.0, min(82.0, float(entry[1]) + dlat)), 4)
                lon = round(max(-179.0, min(179.0, float(entry[2]) + dlon)), 4)
                return lat, lon, str(entry[3]), str(entry[4])
    if fallback is not None:
        dlat, dlon = _jitter(seed + "-fb", 1.8)
        return (
            round(max(-75.0, min(75.0, fallback[0] + dlat)), 4),
            round(max(-178.0, min(178.0, fallback[1] + dlon)), 4),
            fallback[2],
            fallback[3],
        )
    return None, None, "🌐", "全球"


def _classify_news(title: str, default_cat: str) -> str:
    low = (title or "").lower()
    if any(k in low for k in _GEO_KWS):
        return "geopolitics"
    if any(k in low for k in _FIN_KWS):
        return "finance"
    if any(k in low for k in _TECH_KWS):
        return "tech"
    return default_cat if default_cat in ("global", "geopolitics", "finance", "tech") else "global"


def _parse_rss_generic(raw: Optional[bytes], source_label: str, default_cat: str, is_zh: bool, limit: int) -> List[Dict[str, Any]]:
    if not raw:
        return []
    out: List[Dict[str, Any]] = []
    try:
        root = ET.fromstring(raw)
    except ET.ParseError:
        return out
    items = root.findall(".//item")
    if not items:
        # Basic Atom fallback
        ns = {"a": "http://www.w3.org/2005/Atom"}
        for entry in root.findall(".//a:entry", ns)[: limit * 2]:
            title = _strip_html(entry.findtext("a:title", default="", namespaces=ns))
            pub = _strip_html(entry.findtext("a:updated", default="", namespaces=ns) or entry.findtext("a:published", default="", namespaces=ns))
            desc = _strip_html(entry.findtext("a:summary", default="", namespaces=ns))
            if not title or len(title) < 6:
                continue
            out.append({
                "source": source_label, "default_cat": default_cat, "is_zh": is_zh,
                "raw_title": title[:160], "raw_desc": desc[:260], "pub_ms": _parse_pub_ms(pub),
                "pub_raw": pub[:25],
            })
            if len(out) >= limit:
                break
        return out

    for item in items[: limit * 2]:
        title = _strip_html(item.findtext("title") or "")
        desc = _strip_html(item.findtext("description") or "")
        pub = _strip_html(item.findtext("pubDate") or item.findtext("{http://purl.org/dc/elements/1.1/}date") or "")
        if not title or len(title) < 6:
            continue
        # Remove trailing " - Publisher" noise from Google News RSS titles cleanly
        if source_label.startswith("Google ") and " - " in title:
            parts = title.rsplit(" - ", 1)
            if len(parts[0]) >= 8 and len(parts[1]) <= 24:
                title = parts[0].strip()
        low_t = title.lower()
        low_d = desc.lower()
        if any(bad in low_t or bad in low_d for bad in _NOISE_WORDS):
            continue
        out.append({
            "source": source_label, "default_cat": default_cat, "is_zh": is_zh,
            "raw_title": title[:160], "raw_desc": desc[:260], "pub_ms": _parse_pub_ms(pub),
            "pub_raw": pub[:25],
        })
        if len(out) >= limit:
            break
    return out


_SINA_MAP: List[Tuple[str, str, str, str, str]] = [
    ("int_sp500", "^GSPC", "SPX", "标普500", "idx"),
    ("int_nasdaq", "^IXIC", "NDX", "纳斯达克", "idx"),
    ("int_dji", "^DJI", "DJI", "道琼斯", "idx"),
    ("int_nikkei", "^N225", "N225", "日经225", "idx"),
    ("hkHSI", "^HSI", "HSI", "恒生指数", "hk"),
    ("s_sh000001", "000001.SS", "SSE", "上证指数", "idx"),
    ("int_ftse", "^FTSE", "FTSE", "富时100", "idx"),
    ("hf_GC", "GC=F", "GOLD", "纽约黄金", "hf"),
    ("hf_CL", "CL=F", "WTI", "WTI原油", "hf"),
    ("hf_OIL", "BZ=F", "BRENT", "布伦特原油", "hf"),
]


def _parse_sina_quotes(text: str) -> List[Tuple[str, str, str, float, float]]:
    """Return list of (yahoo_sym_key, display, name_zh, price, chg_pct)."""
    by_code: Dict[str, str] = {}
    for line in (text or "").splitlines():
        m = re.match(r'\s*var\s+hq_str_([A-Za-z0-9_]+)="([^"]*)";', line)
        if m:
            by_code[m.group(1)] = m.group(2)
    rows: List[Tuple[str, str, str, float, float]] = []
    for code, ysym, disp, name_zh, kind in _SINA_MAP:
        val = by_code.get(code, "")
        if not val:
            continue
        parts = val.split(",")
        try:
            if kind == "idx" and len(parts) >= 4:
                price = float(parts[1])
                chg = float(parts[3])
            elif kind == "hk" and len(parts) >= 9:
                price = float(parts[6])
                chg = float(parts[8])
            elif kind == "hf" and len(parts) >= 8:
                price = float(parts[0])
                prev = float(parts[7])
                chg = round(((price - prev) / prev) * 100.0, 2) if prev > 0 else 0.0
            else:
                continue
        except ValueError:
            continue
        if price > 0:
            rows.append((ysym, disp, name_zh, round(price, 2), round(chg, 2)))
    return rows


def _fetch_binance_btc() -> Optional[Tuple[str, str, str, float, float]]:
    raw = _fetch_url_bytes("https://api.binance.com/api/v3/ticker/24hr?symbol=BTCUSDT", timeout=5.5, max_bytes=16384)
    if not raw:
        return None
    try:
        doc = json.loads(raw.decode("utf-8", errors="replace"))
        price = float(doc.get("lastPrice") or 0.0)
        chg = float(doc.get("priceChangePercent") or 0.0)
        if price > 0:
            return ("BTC-USD", "BTC", "比特币", round(price, 2), round(chg, 2))
    except (ValueError, TypeError):
        return None
    return None


def _fetch_yahoo_markets(geo: Dict[str, Any]) -> Tuple[List[Dict[str, Any]], List[Dict[str, Any]], str]:
    """Fetch global markets directly from Sina Finance + Binance BTC (falling back to Yahoo spark)."""
    hubs = geo.get("market_hubs") or {}
    parsed_rows: List[Tuple[str, str, str, float, float]] = []

    codes = ",".join(item[0] for item in _SINA_MAP)
    s_raw = _fetch_url_bytes(
        f"https://hq.sinajs.cn/list={codes}",
        timeout=5.5,
        max_bytes=65536,
        extra_headers={"Referer": "https://finance.sina.com.cn"},
    )
    if s_raw:
        parsed_rows.extend(_parse_sina_quotes(s_raw.decode("gbk", errors="replace")))

    btc = _fetch_binance_btc()
    if btc:
        parsed_rows.append(btc)

    markets: List[Dict[str, Any]] = []
    market_points: List[Dict[str, Any]] = []
    up_cnt = 0
    down_cnt = 0

    for ysym, disp, name_zh, price, chg in parsed_rows:
        if chg > 0.05:
            up_cnt += 1
        elif chg < -0.05:
            down_cnt += 1
        hub = hubs.get(ysym) or {}
        final_disp = str(hub.get("display") or disp)[:16]
        final_zh = str(name_zh or hub.get("name_zh") or final_disp)[:32]
        markets.append({
            "symbol": final_disp,
            "name": final_zh,
            "price": round(price, 2),
            "change": chg,
        })
        if isinstance(hub.get("lat"), (int, float)) and isinstance(hub.get("lon"), (int, float)):
            sev = "high" if abs(chg) >= 2.0 else ("medium" if abs(chg) >= 1.0 else "low")
            sign = "+" if chg >= 0 else ""
            market_points.append({
                "id": f"mkt-{ysym}",
                "lat": round(float(hub["lat"]), 4),
                "lon": round(float(hub["lon"]), 4),
                "category": "market",
                "subkind": "exchange",
                "severity": sev,
                "title": f"{hub.get('city', '')} · {final_zh}",
                "metric": f"{final_disp} {price:,.2f} ({sign}{chg:.2f}%)",
            })

    if not markets:
        # Fallback to Yahoo spark if Sina + Binance were unreachable
        symbols = ",".join(_YAHOO_SYMBOLS)
        url = (
            "https://query1.finance.yahoo.com/v8/finance/spark?symbols="
            + urllib.parse.quote(symbols)
            + "&range=1d&interval=15m"
        )
        raw = _fetch_url_bytes(url, timeout=6.0, max_bytes=262144)
        if raw:
            try:
                doc = json.loads(raw.decode("utf-8", errors="replace"))
                for sym in _YAHOO_SYMBOLS:
                    entry = doc.get(sym)
                    if not isinstance(entry, dict):
                        continue
                    closes = [c for c in (entry.get("close") or []) if isinstance(c, (int, float))]
                    if not closes:
                        continue
                    price = float(closes[-1])
                    prev = entry.get("chartPreviousClose")
                    if not isinstance(prev, (int, float)) or prev <= 0:
                        prev = closes[0] if closes[0] > 0 else price
                    chg = round(((price - float(prev)) / float(prev)) * 100.0, 2) if prev else 0.0
                    if chg > 0.05:
                        up_cnt += 1
                    elif chg < -0.05:
                        down_cnt += 1
                    hub = hubs.get(sym) or {}
                    final_disp = str(hub.get("display") or sym)[:16]
                    final_zh = str(hub.get("name_zh") or final_disp)[:32]
                    markets.append({"symbol": final_disp, "name": final_zh, "price": round(price, 2), "change": chg})
            except ValueError:
                pass

    if not markets:
        return markets, market_points, "UNKNOWN"
    verdict = "BULLISH" if up_cnt >= down_cnt + 2 else ("CAUTIOUS" if down_cnt >= up_cnt + 2 else "MIXED")
    return markets, market_points, verdict


def _fetch_usgs_earthquakes() -> List[Dict[str, Any]]:
    eq_by_id: Dict[str, Dict[str, Any]] = {}
    for route in ("4.5_week.geojson", "2.5_day.geojson"):
        raw = _fetch_url_bytes(f"https://earthquake.usgs.gov/earthquakes/feed/v1.0/summary/{route}", timeout=7.0, max_bytes=2 * 1024 * 1024)
        if not raw:
            continue
        try:
            feed = json.loads(raw.decode("utf-8", errors="replace"))
        except ValueError:
            continue
        for feat in (feed.get("features") or [])[:120]:
            props = feat.get("properties") or {}
            geom = feat.get("geometry") or {}
            coords = geom.get("coordinates") or []
            if len(coords) < 3:
                continue
            mag = props.get("mag")
            if not isinstance(mag, (int, float)) or mag < 3.8 or mag > 10.0:
                continue
            eid = str(feat.get("id") or f"{coords[1]:.2f}-{coords[0]:.2f}")
            eq_by_id[eid] = {
                "id": eid,
                "place": str(props.get("place") or "Global Seismic Event")[:64],
                "magnitude": round(float(mag), 1),
                "depth_km": round(float(coords[2] or 0.0), 1),
                "lat": round(float(coords[1]), 4),
                "lon": round(float(coords[0]), 4),
                "occurred_ms": int(props.get("time") or 0),
            }
    eqs = list(eq_by_id.values())
    eqs.sort(key=lambda e: (-e["occurred_ms"], -e["magnitude"]))
    return eqs


def _fetch_eonet_events() -> List[Dict[str, Any]]:
    raw = _fetch_url_bytes("https://eonet.gsfc.nasa.gov/api/v3/events?status=open&limit=15", timeout=7.0, max_bytes=262144)
    if not raw:
        return []
    out: List[Dict[str, Any]] = []
    try:
        doc = json.loads(raw.decode("utf-8", errors="replace"))
    except ValueError:
        return out
    for ev in (doc.get("events") or [])[:15]:
        geoms = ev.get("geometry") or []
        if not geoms:
            continue
        g = geoms[-1]
        coords = g.get("coordinates") or []
        if len(coords) < 2 or not isinstance(coords[0], (int, float)) or not isinstance(coords[1], (int, float)):
            continue
        cats = ev.get("categories") or []
        cat_title = str(cats[0].get("title") if cats else "Hazard")[:24]
        out.append({
            "id": f"eonet-{str(ev.get('id') or len(out))[:20]}",
            "lat": round(float(coords[1]), 4),
            "lon": round(float(coords[0]), 4),
            "category": "natural",
            "subkind": "hazard",
            "severity": "medium",
            "title": str(ev.get("title") or "Natural Hazard")[:60],
            "metric": cat_title,
        })
    return out


def _region_label_for_coord(lat: float, lon: float) -> Tuple[str, str]:
    if 18 <= lat <= 54 and 73 <= lon <= 135:
        return "🇨🇳", "东亚/中国上空"
    if 24 <= lat <= 46 and 123 <= lon <= 148:
        return "🇯🇵", "日本/西太上空"
    if -11 <= lat <= 23 and 92 <= lon <= 141:
        return "🌏", "东南亚上空"
    if 24 <= lat <= 52 and -128 <= lon <= -65:
        return "🇺🇸", "北美上空"
    if -56 <= lat <= 14 and -82 <= lon <= -34:
        return "🌎", "南美上空"
    if 35 <= lat <= 71 and -12 <= lon <= 45:
        return "🇪🇺", "欧洲上空"
    if -36 <= lat <= 35 and -18 <= lon <= 52:
        return "🌍", "非洲上空"
    if -48 <= lat <= -10 and 110 <= lon <= 179:
        return "🇦🇺", "大洋洲上空"
    if lat >= 60:
        return "❄️", "北极高纬空域"
    if lat <= -55:
        return "🧊", "南极高纬空域"
    if -170 <= lon <= -80:
        return "🌊", "太平洋上空"
    if -70 <= lon <= -10:
        return "🌊", "大西洋上空"
    return "🌊", "印度洋上空"


def _fetch_nasa_fireballs() -> List[Dict[str, Any]]:
    raw = _fetch_url_bytes("https://ssd-api.jpl.nasa.gov/fireball.api?limit=10&req-loc=true", timeout=7.0, max_bytes=131072)
    if not raw:
        return []
    out: List[Dict[str, Any]] = []
    try:
        doc = json.loads(raw.decode("utf-8", errors="replace"))
        fields = doc.get("fields") or []
        rows = doc.get("data") or []
        idx = {f: i for i, f in enumerate(fields)}
        for n, row in enumerate(rows[:6]):
            lat_s = row[idx["lat"]]
            lat_d = row[idx["lat-dir"]]
            lon_s = row[idx["lon"]]
            lon_d = row[idx["lon-dir"]]
            if lat_s is None or lon_s is None:
                continue
            lat = float(lat_s) * (-1.0 if str(lat_d).upper() == "S" else 1.0)
            lon = float(lon_s) * (-1.0 if str(lon_d).upper() == "W" else 1.0)
            date_str = str(row[idx["date"]] or "")
            energy = row[idx.get("energy", -1)] if "energy" in idx else None
            impact_e = row[idx.get("impact-e", -1)] if "impact-e" in idx else None
            alt = row[idx.get("alt", -1)] if "alt" in idx else None
            vel = row[idx.get("vel", -1)] if "vel" in idx else None
            flag, loc_lbl = _region_label_for_coord(lat, lon)
            kt_str = f"{float(impact_e):.2f} 千吨 TNT" if impact_e else "微量空爆"
            alt_str = f"{float(alt):.1f} km" if alt else "未标高"
            vel_str = f"{float(vel):.1f} km/s" if vel else "高速再入"
            en_str = f"{float(energy):.1f}×10¹⁰ J" if energy else "待评估"
            story = (
                f"NASA/JPL 近地天体研究中心（CNEOS）大气层火球监测网于 UTC {date_str} "
                f"记录到一次显著流星体空爆事件，测算爆发坐标位于 {loc_lbl}"
                f"（纬度 {lat:+.2f}°，经度 {lon:+.2f}°）。\n\n"
                f"雷达与红外卫星反演显示总辐射能量约为 {en_str}，折合等效冲击当量 {kt_str}；"
                f"峰值亮度海拔 {alt_str}，再入速度约 {vel_str}。此类高能火球在夜空常呈青白或炽橙闪光，"
                f"音爆延迟 1~4 分钟属正常声学传播。"
            )
            stars = 5 if (impact_e and float(impact_e) >= 1.0) else (4 if (impact_e and float(impact_e) >= 0.3) else 3)
            out.append({
                "id": f"live-fb-{n}-{date_str[:10]}",
                "region_group": "uap_declassified",
                "beacon_kind": "fireball",
                "is_live": True,
                "source": "NASA CNEOS Fireballs",
                "country_flag": flag,
                "location": loc_lbl,
                "era": date_str[:16] + "Z",
                "threat_tier": "天象实测 · NASA",
                "rating": stars,
                "title": f"火球空爆：{loc_lbl}（{kt_str}）",
                "taboo": "",
                "lat": round(lat, 4),
                "lon": round(lon, 4),
                "story": story,
                "metric": f"{kt_str} · {alt_str}",
            })
    except Exception:
        pass
    return out


def _fetch_noaa_space_weather() -> Tuple[Dict[str, Any], Optional[Dict[str, Any]]]:
    now_iso = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    sw: Dict[str, Any] = {"kp": None, "scale": "离线", "alert_summary": "暂未获取到 NOAA 最新空间天气简报", "updated_at": now_iso}
    beacon: Optional[Dict[str, Any]] = None
    raw_kp = _fetch_url_bytes("https://services.swpc.noaa.gov/products/noaa-planetary-k-index.json", timeout=6.5, max_bytes=65536)
    if raw_kp:
        try:
            rows = json.loads(raw_kp.decode("utf-8", errors="replace"))
            if isinstance(rows, list) and rows:
                last = rows[-1]
                if isinstance(last, dict):
                    kp_val = float(last.get("Kp") or last.get("kp_index") or 0.0)
                    t_tag = str(last.get("time_tag") or "")
                elif isinstance(last, list) and len(last) >= 2:
                    kp_val = float(last[1])
                    t_tag = str(last[0])
                else:
                    kp_val, t_tag = 0.0, ""
                if kp_val >= 7:
                    scale = "G3+ 强磁暴"
                elif kp_val >= 6:
                    scale = "G2 中等磁暴"
                elif kp_val >= 5:
                    scale = "G1 轻度磁暴"
                elif kp_val >= 4:
                    scale = "地磁活跃"
                else:
                    scale = "地磁平稳"
                sw["kp"] = round(kp_val, 2)
                sw["scale"] = scale
                sw["updated_at"] = t_tag or now_iso
        except Exception:
            pass

    alert_msg = ""
    raw_al = _fetch_url_bytes("https://services.swpc.noaa.gov/products/alerts.json", timeout=6.5, max_bytes=131072)
    if raw_al:
        try:
            alerts = json.loads(raw_al.decode("utf-8", errors="replace"))
            if isinstance(alerts, list) and alerts:
                msg = str(alerts[0].get("message") or "")
                lines = [ln.strip() for ln in msg.splitlines() if ln.strip()]
                keep = [ln for ln in lines if any(k in ln for k in ("WATCH:", "WARNING:", "ALERT:", "Geomagnetic", "Electron", "Proton", "K-index"))]
                alert_msg = " · ".join(keep[:2])[:120] if keep else " ".join(lines[:2])[:120]
                sw["alert_summary"] = alert_msg or sw["alert_summary"]
        except Exception:
            pass

    if sw["kp"] is not None or alert_msg:
        kp_txt = f"Kp {sw['kp']}" if sw["kp"] is not None else "活跃预警"
        beacon = {
            "id": "live-noaa-aurora-oval",
            "region_group": "uap_declassified",
            "beacon_kind": "fireball",
            "is_live": True,
            "source": "NOAA SWPC",
            "country_flag": "🌌",
            "location": "北极地磁极光带 · 冰岛/挪威上空",
            "era": str(sw["updated_at"])[:16],
            "threat_tier": f"空间天气 · {sw['scale']}",
            "rating": 4 if (sw["kp"] or 0) >= 5.0 else 3,
            "title": f"地磁异动：{kp_txt}（{sw['scale']}）",
            "taboo": "",
            "lat": 66.5,
            "lon": 14.0,
            "story": (
                f"NOAA SWPC 空间天气中心最新实测地球行星级地磁指数 {kp_txt}，状态评级「{sw['scale']}」。\n\n"
                f"最新通报：{alert_msg or '太阳风持续作用于地球磁层外缘'}。"
                f"高纬冰岛、挪威与加拿大夜空易现极光帘幕与短波通信杂波。"
            ),
            "metric": f"{kp_txt} · {sw['scale']}",
        }
    return sw, beacon


def _write_cache_atomic(path: Path, payload: Dict[str, Any]) -> None:
    try:
        path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        with tempfile.NamedTemporaryFile(dir=path.parent, mode="w", encoding="utf-8", delete=False) as tmp:
            json.dump(payload, tmp, ensure_ascii=False)
            tmp.flush()
            os.fsync(tmp.fileno())
        os.chmod(tmp.name, 0o600)
        os.replace(tmp.name, path)
    except OSError:
        pass


def _read_cache(path: Path) -> Optional[Dict[str, Any]]:
    if not path.is_file() or path.is_symlink():
        return None
    try:
        doc = json.loads(path.read_text(encoding="utf-8"))
        return doc if isinstance(doc, dict) else None
    except (OSError, ValueError):
        return None


def _wp_cache_path() -> Path:
    return CACHE_DIR / "world_pulse_cache.json"


def _ma_cache_path() -> Path:
    return CACHE_DIR / "mystery_atlas_cache.json"


def collect_world_pulse() -> Dict[str, Any]:
    geo = load_geography_base()
    gaz = geo.get("gazetteer") or []
    now_ms = int(time.time() * 1000)
    now_iso = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    now_short = dt.datetime.now(dt.timezone.utc).strftime("%m-%d %H:%MZ")

    def _fetch_rss_task(spec: Tuple[str, str, str, bool, int]) -> List[Dict[str, Any]]:
        lbl, url, cat, is_zh, lim = spec
        return _parse_rss_generic(_fetch_url_bytes(url, timeout=6.5, max_bytes=512 * 1024), lbl, cat, is_zh, lim)

    raw_news: List[Dict[str, Any]] = []
    markets: List[Dict[str, Any]] = []
    market_points: List[Dict[str, Any]] = []
    verdict = "UNKNOWN"
    quakes: List[Dict[str, Any]] = []
    eonet_pts: List[Dict[str, Any]] = []

    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        rss_futs = [pool.submit(_fetch_rss_task, spec) for spec in _NEWS_FEEDS]
        mkt_fut = pool.submit(_fetch_yahoo_markets, geo)
        eq_fut = pool.submit(_fetch_usgs_earthquakes)
        eo_fut = pool.submit(_fetch_eonet_events)
        for fut in rss_futs:
            try:
                raw_news.extend(fut.result(timeout=9))
            except Exception:
                pass
        try:
            markets, market_points, verdict = mkt_fut.result(timeout=9)
        except Exception:
            pass
        try:
            quakes = eq_fut.result(timeout=10)
        except Exception:
            pass
        try:
            eonet_pts = eo_fut.result(timeout=9)
        except Exception:
            pass

    # Deduplicate news by normalized prefix and sort newest first
    raw_news.sort(key=lambda x: -x["pub_ms"])
    dedup_news: List[Dict[str, Any]] = []
    seen_titles = set()
    for it in raw_news:
        key = re.sub(r"[^a-z0-9\u4e00-\u9fff]+", "", it["raw_title"].lower())[:28]
        if not key or key in seen_titles:
            continue
        seen_titles.add(key)
        dedup_news.append(it)
        if len(dedup_news) >= 52:
            break

    en_titles = [it["raw_title"] for it in dedup_news if _needs_zh_translation(it["raw_title"])]
    tr_map = translate_titles_zh(en_titles, timeout=5.0)

    live_news: List[Dict[str, Any]] = []
    for i, it in enumerate(dedup_news):
        title_zh = tr_map.get(it["raw_title"], it["raw_title"])
        cat = _classify_news(title_zh + " " + it["raw_title"], it["default_cat"])
        low_comb = (title_zh + " " + it["raw_title"]).lower()
        sev = "high" if any(k in low_comb for k in _ALERT_KWS) else ("medium" if cat == "geopolitics" else "low")
        lat, lon, flag, loc_zh = geolocate_text(title_zh + " " + it["raw_title"], gaz, f"news-{i}-{it['raw_title'][:20]}")
        live_news.append({
            "id": f"ln-{hashlib.sha1((it['source'] + it['raw_title']).encode('utf-8')).hexdigest()[:10]}",
            "ts": _iso_short(it["pub_ms"]) or now_short,
            "published_ms": it["pub_ms"],
            "age_label": _age_label(it["pub_ms"], now_ms),
            "source": it["source"],
            "category": cat,
            "severity": sev,
            "title": title_zh[:72],
            "country_flag": flag,
            "location_zh": loc_zh,
            "lat": lat,
            "lon": lon,
        })

    # Chokepoints dynamically enriched with live news hits
    chokepoints_out: List[Dict[str, Any]] = []
    points: List[Dict[str, Any]] = list(market_points)
    choke_sev_map: Dict[str, str] = {}
    counts = {"market": len(market_points), "aviation": 0, "natural": 0, "infra": 0}
    for cp in (geo.get("chokepoints") or []):
        cid = str(cp["id"])
        kws = [str(k).lower() for k in (cp.get("keywords") or [])]
        hits = sum(1 for n in live_news if any(k in n["title"].lower() for k in kws))
        score = min(100, int(cp.get("disruptionScore") or 0) + hits * 10)
        base_status = str(cp.get("status") or "green").lower()
        if score >= 60 or base_status == "red":
            status_s, sev = "red", "high"
        elif score >= 25 or base_status in ("yellow", "amber", "orange"):
            status_s, sev = "amber", "medium"
        else:
            status_s, sev = "green", "low"
        choke_sev_map[cid] = sev
        name_zh = str(cp.get("name_zh") or cp.get("name") or cid)
        desc_zh = str(cp.get("desc_zh") or cp.get("desc") or "")
        live_note = f"关联最新快讯 {hits} 条" if hits > 0 else "常规通航监测"
        chokepoints_out.append({
            "id": cid,
            "name": str(cp.get("name") or name_zh),
            "name_zh": name_zh,
            "lat": round(float(cp["lat"]), 4),
            "lon": round(float(cp["lon"]), 4),
            "status": status_s,
            "score": score,
            "desc_zh": desc_zh,
            "live_note": live_note,
        })
        points.append({
            "id": f"cp-{cid}",
            "lat": round(float(cp["lat"]), 4),
            "lon": round(float(cp["lon"]), 4),
            "category": "infra",
            "subkind": "chokepoint",
            "severity": sev,
            "title": f"海峡咽喉 · {name_zh}",
            "metric": f"RISK {score}/100 · {status_s.upper()} · {live_note}",
        })
        counts["infra"] += 1

    # Earthquakes on globe + recent_quakes list (fresh 24h M4.2+ prioritized)
    seen_nat_cells = set()
    recent_quakes: List[Dict[str, Any]] = []
    cutoff_24h = now_ms - 86_400_000
    for eq in quakes[:95]:
        cell = (round(eq["lat"], 1), round(eq["lon"], 1))
        if cell in seen_nat_cells:
            continue
        seen_nat_cells.add(cell)
        mag = eq["magnitude"]
        sev = "high" if mag >= 5.5 else ("medium" if mag >= 4.7 else "low")
        ts_str = _iso_short(eq["occurred_ms"]) or now_short
        points.append({
            "id": f"eq-{eq['id'][:20]}",
            "lat": eq["lat"],
            "lon": eq["lon"],
            "category": "natural",
            "subkind": "earthquake",
            "severity": sev,
            "title": eq["place"],
            "metric": f"M{mag:.1f} · 深 {eq['depth_km']:.0f}km · {ts_str}",
            "magnitude": mag,
        })
        counts["natural"] += 1
        if len(recent_quakes) < 12 and eq["occurred_ms"] >= cutoff_24h and mag >= 4.2:
            recent_quakes.append({
                "id": f"eq-{eq['id'][:20]}",
                "place": eq["place"],
                "magnitude": mag,
                "depth_km": eq["depth_km"],
                "ts": ts_str,
                "age_label": _age_label(eq["occurred_ms"], now_ms),
                "severity": sev,
                "lat": eq["lat"],
                "lon": eq["lon"],
            })
    if not recent_quakes:
        for eq in quakes[:8]:
            mag = eq["magnitude"]
            recent_quakes.append({
                "id": f"eq-{eq['id'][:20]}",
                "place": eq["place"],
                "magnitude": mag,
                "depth_km": eq["depth_km"],
                "ts": _iso_short(eq["occurred_ms"]) or now_short,
                "age_label": _age_label(eq["occurred_ms"], now_ms),
                "severity": "high" if mag >= 5.5 else ("medium" if mag >= 4.7 else "low"),
                "lat": eq["lat"],
                "lon": eq["lon"],
            })

    for ev in eonet_pts:
        points.append(ev)
        counts["natural"] += 1

    # Aviation hubs (57 global trunk airports)
    for hub in (geo.get("aviation_hubs") or [])[:60]:
        points.append({
            "id": f"av-{hub['iata']}",
            "lat": round(float(hub["lat"]), 4),
            "lon": round(float(hub["lon"]), 4),
            "category": "aviation",
            "subkind": "airport",
            "severity": "low",
            "title": f"{hub['iata']} · {hub['city']}",
            "metric": "全球核心航网枢纽",
        })
        counts["aviation"] += 1

    # Great-circle arcs & submarine cables
    _sev_ord = {"low": 0, "medium": 1, "high": 2}
    arcs: List[Dict[str, Any]] = []
    for arc in (geo.get("arcs") or []):
        cp_id = arc.get("chokepoint_id")
        sev = choke_sev_map.get(cp_id, "low") if cp_id else "low"
        arcs.append({
            "id": arc["id"],
            "from_lat": arc["from_lat"],
            "from_lon": arc["from_lon"],
            "to_lat": arc["to_lat"],
            "to_lon": arc["to_lon"],
            "category": arc["category"],
            "severity": sev,
            "label": arc["label"],
        })
    watch_ids = set(geo.get("watch_cable_ids") or [])
    red_sea_alert = choke_sev_map.get("bab_el_mandeb") in ("high", "medium") or choke_sev_map.get("hormuz_strait") == "high"
    cables = [
        {
            "id": cb["id"],
            "name": cb["name"],
            "status": "watch" if (red_sea_alert and cb["id"] in watch_ids) else "nominal",
            "coordinates": cb["coordinates"],
        }
        for cb in (geo.get("cables") or [])
    ]

    # Backward-compatible ticker_intel (fresh news first, then high-risk straits & recent M5+ quakes)
    ticker_intel: List[Dict[str, Any]] = []
    for n in live_news[:12]:
        ticker_intel.append({
            "id": f"ti-{n['id']}",
            "ts": n["ts"],
            "category": "news",
            "severity": n["severity"],
            "title": n["title"],
            "detail": f"{n['source']} · {n['location_zh']}",
            "lat": n["lat"],
            "lon": n["lon"],
        })
    for cp in sorted(chokepoints_out, key=lambda c: -c["score"])[:4]:
        if cp["status"] != "green":
            ticker_intel.append({
                "id": f"ti-cp-{cp['id']}",
                "ts": now_short,
                "category": "strait",
                "severity": "high" if cp["status"] == "red" else "medium",
                "title": f"{cp['name_zh']} · {cp['status'].upper()}",
                "detail": f"风险 {cp['score']}/100 · {cp['live_note']}",
                "lat": cp["lat"],
                "lon": cp["lon"],
            })
    for q in recent_quakes[:4]:
        if q["magnitude"] >= 4.8:
            ticker_intel.append({
                "id": f"ti-{q['id']}",
                "ts": q["ts"],
                "category": "quake",
                "severity": q["severity"],
                "title": f"M{q['magnitude']:.1f} 地震 · {q['place'][:32]}",
                "detail": f"深度 {q['depth_km']:.0f}km · {q['age_label']}",
                "lat": q["lat"],
                "lon": q["lon"],
            })

    has_live_data = bool(live_news or markets or quakes)
    if not has_live_data:
        cached = _read_cache(_wp_cache_path())
        if cached:
            cached["stale"] = True
            return cached

    payload: Dict[str, Any] = {
        "ok": True,
        "stale": not has_live_data,
        "collector_mode": "local-autonomous",
        "updated_at": now_iso,
        "macro_verdict": verdict,
        "counts": counts,
        "total_points": len(points),
        "markets": markets,
        "points": points,
        "arcs": arcs,
        "cables": cables,
        "ticker_intel": ticker_intel[:20],
        "live_news": live_news,
        "chokepoints": chokepoints_out,
        "recent_quakes": recent_quakes,
    }
    if has_live_data:
        _write_cache_atomic(_wp_cache_path(), payload)
    with _WP_LOCK:
        _WP_MEM["ts"] = time.monotonic()
        _WP_MEM["payload"] = payload
    return payload


def collect_mystery_atlas() -> Dict[str, Any]:
    geo = load_geography_base()
    gaz = geo.get("gazetteer") or []
    base_doc = load_mystery_dossiers()
    dossiers = list(base_doc.get("dossiers") or [])
    ley_lines = list(base_doc.get("ley_lines") or [])
    now_iso = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

    def _fetch_m_rss(spec: Tuple[str, str, str, bool, int]) -> List[Dict[str, Any]]:
        lbl, url, dkind, is_zh, lim = spec
        items = _parse_rss_generic(_fetch_url_bytes(url, timeout=6.5, max_bytes=384 * 1024), lbl, dkind, is_zh, lim)
        for x in items:
            x["default_kind"] = dkind
        return items

    fireballs: List[Dict[str, Any]] = []
    space_weather: Dict[str, Any] = {"kp": None, "scale": "离线", "alert_summary": "等待 NOAA 实时数据", "updated_at": now_iso}
    aurora_beacon: Optional[Dict[str, Any]] = None
    rss_raw: List[Dict[str, Any]] = []

    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        fb_fut = pool.submit(_fetch_nasa_fireballs)
        sw_fut = pool.submit(_fetch_noaa_space_weather)
        rss_futs = [pool.submit(_fetch_m_rss, s) for s in _MYSTERY_RSS_FEEDS]
        try:
            fireballs = fb_fut.result(timeout=9)
        except Exception:
            pass
        try:
            space_weather, aurora_beacon = sw_fut.result(timeout=9)
        except Exception:
            pass
        for fut in rss_futs:
            try:
                rss_raw.extend(fut.result(timeout=9))
            except Exception:
                pass

    seen = set()
    rss_dedup: List[Dict[str, Any]] = []
    for it in rss_raw:
        k = it["raw_title"].lower()[:36]
        if k in seen:
            continue
        seen.add(k)
        rss_dedup.append(it)

    en_titles = [it["raw_title"] for it in rss_dedup if _needs_zh_translation(it["raw_title"])]
    en_descs: List[str] = []
    for it in rss_dedup[:20]:
        rd = (it.get("raw_desc") or "").strip()[:220]
        if rd and rd != it["raw_title"].strip() and _needs_zh_translation(rd):
            en_descs.append(rd)
    tr_map = translate_titles_zh(en_titles + en_descs, timeout=5.0)

    live_items: List[Dict[str, Any]] = []
    live_items.extend(fireballs[:6])
    if aurora_beacon:
        live_items.append(aurora_beacon)

    zh_count = 0
    en_count = 0
    translated_en = 0
    fallback_zones = [
        (39.5, -97.0, "🇺🇸", "北美目击观察"),
        (53.4, -2.2, "🇬🇧", "英国异闻观察"),
        (35.7, 139.6, "🇯🇵", "东亚异闻观察"),
        (13.8, 100.5, "🇹🇭", "东南亚异闻观察"),
        (-25.3, 133.8, "🇦🇺", "南半球目击观察"),
        (46.5, 2.2, "🇪🇺", "欧洲异闻观察"),
    ]
    for i, it in enumerate(rss_dedup):
        if it["is_zh"]:
            zh_count += 1
        else:
            en_count += 1
        combined = it["raw_title"] + " " + it["raw_desc"]
        fb_zone = fallback_zones[i % len(fallback_zones)]
        lat, lon, flag, loc_lbl = geolocate_text(combined, gaz, f"mys-{i}-{it['raw_title'][:20]}", fallback=fb_zone)
        is_ufo = (it["default_kind"] == "ufo") or any(w in combined.lower() for w in ("ufo", "uap", "alien", "orb", "不明飛行物", "不明飞行物"))
        bkind = "ufo" if is_ufo else "ghost"
        rgroup = "uap_declassified" if is_ufo else "world_folklore"
        zh_t = tr_map.get(it["raw_title"], "")
        if not it["is_zh"] and zh_t and zh_t != it["raw_title"]:
            translated_en += 1
        title = zh_t if zh_t else it["raw_title"]
        raw_desc_trimmed = (it.get("raw_desc") or "").strip()[:220]
        if raw_desc_trimmed and raw_desc_trimmed != it["raw_title"].strip():
            zh_d = tr_map.get(raw_desc_trimmed, "")
            story = (zh_d if (zh_d and zh_d != raw_desc_trimmed) else raw_desc_trimmed)
        else:
            story = title
        live_items.append({
            "id": f"live-m-{hashlib.sha1((it['source'] + it['raw_title']).encode('utf-8')).hexdigest()[:10]}",
            "region_group": rgroup,
            "beacon_kind": bkind,
            "is_live": True,
            "source": it["source"],
            "country_flag": flag,
            "location": loc_lbl,
            "era": it["pub_raw"] or now_iso[:10],
            "threat_tier": "实时目击/快讯" if is_ufo else "灵异动态快讯",
            "rating": 3,
            "title": title[:54],
            "taboo": "",
            "lat": lat,
            "lon": lon,
            "story": story,
            "metric": it["source"],
        })

    live_stale = False
    if not live_items:
        cached = _read_cache(_ma_cache_path())
        if cached and cached.get("live_items"):
            live_items = list(cached.get("live_items") or [])
            space_weather = dict(cached.get("space_weather") or space_weather)
            live_stale = True

    # Enrich curated mystery dossiers with cached Wikimedia landmark photos (via /api/v2/media-proxy)
    try:
        img_map = _resolve_mystery_landmark_images(dossiers)
    except Exception:
        img_map = {}
    enriched_dossiers: List[Dict[str, Any]] = []
    for d in dossiers:
        dd = dict(d)
        did = str(dd.get("id") or "")
        if img_map.get(did):
            dd["image_url"] = img_map[did]
        enriched_dossiers.append(dd)
    dossiers = enriched_dossiers

    counts = {
        "southeast_asia": 0,
        "japan_korea": 0,
        "world_folklore": 0,
        "uap_declassified": 0,
        "live_items": len(live_items),
        "ley_lines": len(ley_lines),
        "with_image": sum(1 for d in dossiers if d.get("image_url")),
    }
    for d in dossiers:
        rg = str(d.get("region_group") or "")
        if rg in counts:
            counts[rg] += 1

    payload: Dict[str, Any] = {
        "ok": True,
        "stale": live_stale,
        "collector_mode": "local-autonomous",
        "updated_at": now_iso,
        "counts": counts,
        "live_counts": {
            "total_live": len(live_items),
            "fireballs": len(fireballs[:6]),
            "translated_en": translated_en,
            "rss_zh": zh_count,
            "rss_en": en_count,
        },
        "space_weather": space_weather,
        "total_dossiers": len(dossiers),
        "ley_lines": ley_lines,
        "dossiers": dossiers,
        "live_items": live_items,
    }
    if live_items and not live_stale:
        _write_cache_atomic(_ma_cache_path(), payload)
    with _MA_LOCK:
        _MA_MEM["ts"] = time.monotonic()
        _MA_MEM["payload"] = payload
    return payload


# ---------------------------------------------------------------------------
# Stage 1 (b20): Safe Media Cache Proxy, History-Today & Mystery Landmarks
# ---------------------------------------------------------------------------

WIKI_UA = "ChatCinemaBot/2.0 (local-autonomous-cache; AppleTV/tvOS) Python-urllib/3.9"
ALLOWED_MEDIA_DOMAINS = ("wikimedia.org", "wikipedia.org", "nasa.gov", "archive.org")
MEDIA_CACHE_DIR = Path(os.environ.get("HOME_COLLECTOR_MEDIA_CACHE_DIR", str(CACHE_DIR / "media")))
MEDIA_CACHE_QUOTA_BYTES = int(os.environ.get("HOME_COLLECTOR_MEDIA_QUOTA_BYTES", str(500 * 1024 * 1024)))
MEDIA_CACHE_SOFT_BYTES = int(MEDIA_CACHE_QUOTA_BYTES * 0.90)
MAX_IMAGE_BYTES = 8 * 1024 * 1024
MAX_VIDEO_BYTES = 20 * 1024 * 1024
MAX_TRANSCODE_PER_CYCLE = 4

_MEDIA_LOCK = threading.Lock()
_TRANSCODE_SEM = threading.Semaphore(1)
_HISTORY_LOCK = threading.Lock()
_HISTORY_MEM: Dict[str, Tuple[float, Dict[str, Any]]] = {}
_HIST_CITIES_CACHE: Dict[str, Any] = {"path": "", "doc": None}
_MYSTERY_IMG_MEM: Dict[str, Any] = {"ts": None, "map": {}}

_MYSTERY_WIKI_MAP: Dict[str, str] = {
    "sea-sathorn-unique": "Sathorn Unique Tower",
    "sea-mae-nak": "Mae Nak Phra Khanong",
    "sea-chiangmai-lanna-temple": "Wat Chedi Luang",
    "sea-genting-amber-court": "Genting Highlands",
    "sea-penang-war-museum": "Penang War Museum",
    "sea-highland-towers": "Highland Towers collapse",
    "sea-old-changi-hospital": "Changi Hospital",
    "sea-bukit-brown-pontianak": "Bukit Brown Cemetery",
    "sea-krasue-penanggalan": "Krasue",
    "sea-kuman-thong-folklore": "Kuman Thong",
    "sea-nyai-roro-kidul-308": "Nyai Roro Kidul",
    "sea-bali-trunyan": "Trunyan",
    "sea-lawang-sewu": "Lawang Sewu",
    "sea-toko-merah-jakarta": "Toko Merah",
    "sea-diplomat-hotel-baguio": "Diplomat Hotel",
    "sea-manila-film-center": "Manila Film Center",
    "sea-clark-air-base-hospital": "Clark Air Base",
    "sea-thuan-kieu-plaza": "Thuan Kieu Plaza",
    "sea-dalat-ghost-villas": "Da Lat",
    "sea-hcmc-art-museum-mansion": "Ho Chi Minh City Museum of Fine Arts",
    "sea-bokor-hill-station": "Bokor Hill Station",
    "sea-inya-lake-yangon": "Inya Lake",
    "sea-ho-lo-monastery-luangprabang": "Luang Prabang",
    "jp-masakado-kubizuka": "Taira no Masakado",
    "jp-oiwa-inari": "Yotsuya Kaidan",
    "jp-old-inunaki-tunnel": "Inunaki Tunnel",
    "jp-kiyotaki-tunnel": "Arashiyama",
    "jp-ichijo-modoribashi": "Ichijō Modoribashi",
    "jp-aokigahara-forest": "Aokigahara",
    "jp-nakagusuku-hotel": "Nakagusuku Castle",
    "jp-osorezan": "Mount Osore",
    "jp-hachioji-castle": "Hachiōji Castle",
    "jp-shizuishi-ireinomori": "All Nippon Airways Flight 58",
    "jp-yubetsu-coal-mine": "Hashima Island",
    "jp-sunshine-sugamo": "Sunshine 60",
    "jp-tojinbo-cliffs": "Tōjinbō",
    "kr-gonjiam-hospital": "Gonjiam Psychiatric Hospital",
    "kr-inwangsan-guksadang": "Inwangsan",
    "kr-jeju-shaman-caves": "Manjanggul",
    "kr-oksu-station": "Oksu station",
    "kr-paro-lake": "Paro Lake",
    "kr-ganghwa-school": "Ganghwa Island",
    "kr-taejongdae-busan": "Taejongdae",
    "wf-mary-kings-close": "Mary King's Close",
    "wf-highgate-cemetery": "Highgate Cemetery",
    "wf-hoia-baciu-forest": "Hoia Forest",
    "wf-paris-catacombs": "Catacombs of Paris",
    "wf-poveglia-island": "Poveglia",
    "wf-island-of-the-dolls": "Island of the Dolls",
    "wf-lalaurie-mansion": "Delphine LaLaurie",
    "wf-winchester-mystery-house": "Winchester Mystery House",
    "wf-salem-witch-trials": "Salem witch trials",
    "wf-nazca-lines-peru": "Nazca lines",
    "wf-monte-cristo-australia": "Monte Cristo Homestead",
    "wf-sedlec-ossuary": "Sedlec Ossuary",
    "wf-leap-castle-ireland": "Leap Castle",
    "wf-hk-high-street-hospital": "Sai Ying Pun Community Complex",
    "wf-hk-tat-tak-school": "Ping Shan",
    "wf-hk-brides-pool": "Bride's Pool",
    "wf-hk-murray-house": "Murray House",
    "wf-hk-waterfall-bay": "Waterfall Bay, Hong Kong",
    "wf-tw-grand-hyatt-taipei": "Grand Hyatt Taipei",
    "wf-tw-minxiong-mansion": "Minxiong",
    "wf-tw-keelung-ghost-house": "Keelung",
    "wf-tw-xinglin-hospital": "Tainan",
    "wf-mo-coloane-shipyards": "Lai Chi Vun",
    "uap-nimitz-tictactoe": "Pentagon UFO videos",
    "uap-roswell-1947": "Roswell incident",
    "uap-phoenix-lights": "Phoenix Lights",
    "uap-rendlesham-forest": "Rendlesham Forest incident",
    "uap-belgian-wave-1989": "Belgian UFO wave",
    "uap-dyatlov-pass": "Dyatlov Pass incident",
    "uap-tunguska-1908": "Tunguska event",
    "uap-uvb76-buzzer": "UVB-76",
    "uap-bermuda-triangle": "Bermuda Triangle",
    "uap-dragon-triangle": "Devil's Sea",
    "uap-gobekli-tepe": "Göbekli Tepe",
    "uap-atacama-orbs": "Atacama Desert",
    "uap-ariel-school-1994": "Ariel School UFO incident",
    "uap-colares-brazil-1977": "Operação Prato",
    "uap-tehran-1976": "1976 Tehran UFO incident",
    "uap-calvine-photo": "Calvine photograph",
    "uap-washington-1952": "1952 Washington, D.C. UFO incident",
    "uap-valensole-1965": "Valensole UFO incident",
    "uap-hessdalen-lights": "Hessdalen lights",
    "uap-hayu-marca-peru": "Hayu Marca",
}

_STRICT_CURATED_EVENT_VIDEOS: List[Tuple[str, Tuple[int, int], set, Tuple[str, ...], str]] = [
    (
        "east_europe_1989_reunification",
        (1989, 1990),
        {"Q82425", "Q5086", "Q184425", "Q56039", "Q151179"},
        (
            "勃兰登堡门", "勃蘭登堡門", "柏林墙", "柏林圍牆", "两德统一", "兩德統一",
            "东欧剧变", "東歐劇變", "罗马尼亚革命", "羅馬尼亞革命",
            "brandenburg gate", "berlin wall", "romanian revolution", "german reunification",
        ),
        "https://upload.wikimedia.org/wikipedia/commons/6/6c/Easter_Eurpoean_revolution_1989_and_Germany_Reunification_1990_with_present_President.webm",
    ),
    (
        "apollo_program_launch",
        (1967, 1975),
        {"Q43653", "Q180515", "Q178871", "Q48546", "Q194068"},
        (
            "阿波罗8号", "阿波羅8號", "阿波罗11号", "阿波羅11號", "阿波罗15号", "阿波羅15號",
            "阿波罗17号", "阿波羅17號", "阿波罗计划", "阿波羅計畫", "土星5号",
            "apollo 8", "apollo 11", "apollo 15", "apollo 17", "saturn v",
        ),
        "https://upload.wikimedia.org/wikipedia/commons/0/06/Apollo_15_launch.ogv",
    ),
    (
        "berlin_wall_memorial",
        (1961, 1991),
        {"Q5086"},
        ("柏林墙", "柏林圍牆", "berlin wall"),
        "https://upload.wikimedia.org/wikipedia/commons/2/2e/Berlin_Wall_segment_in_Los_Angeles.webm",
    ),
]

_BLOCKED_VIDEO_TERMS = ("concentration", "camp", "holocaust", "massacre", "execution", "gore", "autopsy")

_EAST_ASIA_KWS = (
    "中国", "中國", "北京", "北平", "南京", "上海", "广州", "廣州", "香港", "澳门", "澳門", "台北", "臺北", "台湾", "臺灣",
    "长安", "長安", "洛阳", "洛陽", "开封", "開封", "杭州", "西安", "阳江", "唐朝", "宋朝", "汉朝", "漢朝", "明朝", "清朝", "秦朝", "元朝",
    "日本", "东京", "東京", "京都", "广岛", "廣島", "长崎", "長崎", "奄美", "冲绳", "沖繩", "韩国", "韓國", "首尔", "首爾", "朝鲜", "朝鮮", "越南", "南海",
)
_CULTURE_SCI_KWS = (
    "科学", "科學", "发现", "發現", "发明", "發明", "天文", "太空", "航天", "火箭", "卫星", "衛星", "诺贝尔", "諾貝爾", "疫苗", "医学", "醫學",
    "物理", "化学", "化學", "数学", "數學", "交响", "交響", "歌剧", "歌劇", "电影", "電影", "文学", "文學", "诗歌", "詩歌", "考古", "打捞", "打撈",
    "铁路", "鐵路", "艺术", "藝術", "音乐", "音樂", "博物馆", "博物館", "science", "space", "apollo", "symphony", "novel", "vaccine", "physics",
)


def _is_disallowed_ip(ip_str: str) -> bool:
    try:
        addr = ipaddress.ip_address(ip_str)
    except ValueError:
        return True
    if addr.version == 6 and addr.ipv4_mapped is not None:
        addr = addr.ipv4_mapped
    return (
        addr.is_private
        or addr.is_loopback
        or addr.is_link_local
        or addr.is_reserved
        or addr.is_multicast
        or addr.is_unspecified
        or (addr in ipaddress.ip_network("100.64.0.0/10"))
    )


def validate_media_proxy_url(url: str) -> str:
    """Fail-closed SSRF validator allowing HTTPS media from explicit public archives only."""
    cleaned = (url or "").strip()
    if not cleaned or len(cleaned) > 2048:
        raise PermissionError("Invalid media URL")
    parsed = urllib.parse.urlsplit(cleaned)
    if parsed.scheme.lower() != "https":
        raise PermissionError("Only HTTPS media URLs allowed")
    if parsed.username or parsed.password:
        raise PermissionError("Credentials forbidden in media URL")
    if parsed.port not in (None, 443):
        raise PermissionError("Non-standard port forbidden")
    host = (parsed.hostname or "").lower().rstrip(".")
    if not host:
        raise PermissionError("Missing host")
    try:
        ipaddress.ip_address(host)
        raise PermissionError("IP literals forbidden")
    except ValueError:
        pass
    if not any(host == d or host.endswith("." + d) for d in ALLOWED_MEDIA_DOMAINS):
        raise PermissionError(f"Domain not whitelisted: {host}")
    return cleaned


class _SafeRedirectHandler(urllib.request.HTTPRedirectHandler):
    max_repeats = 4
    max_redirections = 4

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        validate_media_proxy_url(newurl)
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def _check_direct_dns_safe(url: str) -> None:
    host = (urllib.parse.urlsplit(url).hostname or "").strip()
    if not host:
        raise PermissionError("Missing host")
    infos = socket.getaddrinfo(host, 443, type=socket.SOCK_STREAM)
    if not infos:
        raise PermissionError("DNS resolution failed")
    for info in infos:
        ip_str = info[4][0]
        if _is_disallowed_ip(ip_str):
            raise PermissionError(f"Resolved private IP blocked: {ip_str}")


def _fetch_wiki_json(url: str, timeout: float = 9.0, max_bytes: int = 4 * 1024 * 1024) -> Optional[Dict[str, Any]]:
    validate_media_proxy_url(url)
    proxy_url = detect_local_proxy()
    modes: List[Optional[str]] = [proxy_url, None] if proxy_url else [None]
    for prx in modes:
        try:
            if not prx:
                _check_direct_dns_safe(url)
            handler = urllib.request.ProxyHandler({"http": prx, "https": prx} if prx else {})
            opener = urllib.request.build_opener(handler, _SafeRedirectHandler())
            req = urllib.request.Request(
                url,
                headers={"User-Agent": WIKI_UA, "Accept": "application/json", "Accept-Encoding": "gzip"},
            )
            with opener.open(req, timeout=timeout) as resp:
                if getattr(resp, "status", 200) != 200:
                    continue
                raw = resp.read(max_bytes)
                if (resp.headers.get("Content-Encoding") or "").lower() == "gzip":
                    raw = gzip.decompress(raw)
                doc = json.loads(raw.decode("utf-8", errors="replace"))
                if isinstance(doc, dict):
                    return doc
        except Exception:
            continue
    return None


def _media_proxy_href(url: str, kind: str = "image") -> str:
    return f"/api/v2/media-proxy?kind={kind}&url=" + urllib.parse.quote(url, safe="")


def _enforce_media_cache_lru() -> None:
    if not MEDIA_CACHE_DIR.is_dir():
        return
    entries: List[Tuple[float, int, Path]] = []
    total = 0
    for p in MEDIA_CACHE_DIR.iterdir():
        if not p.is_file() or p.name.startswith(".") or p.suffix == ".tmp":
            continue
        try:
            st = p.stat()
            entries.append((st.st_mtime, st.st_size, p))
            total += st.st_size
        except OSError:
            continue
    if total <= MEDIA_CACHE_QUOTA_BYTES:
        return
    entries.sort(key=lambda x: x[0])
    for _, sz, p in entries:
        if total <= MEDIA_CACHE_SOFT_BYTES:
            break
        try:
            p.unlink()
            total -= sz
        except OSError:
            pass


def _detect_image_ext_and_mime(head: bytes) -> Tuple[str, str]:
    if head.startswith(b"\xff\xd8\xff"):
        return ".jpg", "image/jpeg"
    if head.startswith(b"\x89PNG\r\n\x1a\n"):
        return ".png", "image/png"
    if head[:4] == b"RIFF" and head[8:12] == b"WEBP":
        return ".webp", "image/webp"
    if head.startswith(b"GIF8"):
        return ".gif", "image/gif"
    return "", ""


def _find_ffmpeg_bin() -> Optional[str]:
    cand = Path(os.environ.get("CHATCINEMA_FFMPEG_BIN", "")) if os.environ.get("CHATCINEMA_FFMPEG_BIN") else Path("/nonexistent-ffmpeg")
    if cand.is_file() and os.access(cand, os.X_OK):
        return str(cand)
    return shutil.which("ffmpeg")


def _transcode_to_mp4(src_path_or_url: str, out_mp4: Path, duration_sec: int = 14) -> bool:
    ffmpeg = _find_ffmpeg_bin()
    if not ffmpeg:
        return False
    proxy_url = detect_local_proxy()
    env = dict(os.environ)
    if src_path_or_url.startswith("https://") and proxy_url:
        env["http_proxy"] = proxy_url
        env["https_proxy"] = proxy_url
        env["HTTP_PROXY"] = proxy_url
        env["HTTPS_PROXY"] = proxy_url
    tmp_out = out_mp4.with_suffix(".part.mp4")
    codecs = [("h264_videotoolbox", ["-b:v", "1400k"]), ("libx264", ["-preset", "ultrafast", "-crf", "25"])]
    for vcodec, vopts in codecs:
        for with_audio in (True, False):
            cmd = []
            if shutil.which("nice"):
                cmd.extend(["nice", "-n", "10"])
            cmd.extend([
                ffmpeg, "-y", "-hide_banner", "-loglevel", "error",
            ])
            if src_path_or_url.startswith(("http://", "https://")):
                cmd.extend(["-user_agent", WIKI_UA])
            cmd.extend([
                "-t", str(duration_sec),
                "-i", src_path_or_url,
                "-vf", "scale='min(854,iw)':-2",
                "-c:v", vcodec,
            ])
            cmd.extend(vopts)
            cmd.extend(["-pix_fmt", "yuv420p"])
            if with_audio:
                cmd.extend(["-c:a", "aac", "-b:a", "96k"])
            else:
                cmd.append("-an")
            cmd.extend(["-movflags", "+faststart", str(tmp_out)])
            try:
                res = subprocess.run(cmd, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=45)
                if res.returncode == 0 and tmp_out.is_file() and tmp_out.stat().st_size > 10_000:
                    os.chmod(tmp_out, 0o600)
                    os.replace(tmp_out, out_mp4)
                    return True
            except Exception:
                pass
            try:
                if tmp_out.is_file():
                    tmp_out.unlink()
            except OSError:
                pass
    return False


def fetch_or_cache_media(url: str, kind: str = "image", allow_transcode: bool = True) -> Tuple[Optional[Path], str]:
    """Validate, cache, and return (local_path, mime_type) for whitelisted public media."""
    safe_url = validate_media_proxy_url(url)
    norm_kind = kind if kind in ("image", "video", "audio") else "image"
    MEDIA_CACHE_DIR.mkdir(mode=0o700, parents=True, exist_ok=True)
    digest = hashlib.sha256(f"{norm_kind}:{safe_url}".encode("utf-8")).hexdigest()[:28]

    if norm_kind == "image":
        for ext, mime in ((".jpg", "image/jpeg"), (".png", "image/png"), (".webp", "image/webp"), (".gif", "image/gif")):
            p = MEDIA_CACHE_DIR / f"img-{digest}{ext}"
            if p.is_file() and p.stat().st_size > 128:
                try:
                    os.utime(p, None)
                except OSError:
                    pass
                return p, mime
        proxy_url = detect_local_proxy()
        modes: List[Optional[str]] = [proxy_url, None] if proxy_url else [None]
        for prx in modes:
            try:
                if not prx:
                    _check_direct_dns_safe(safe_url)
                opener = urllib.request.build_opener(
                    urllib.request.ProxyHandler({"http": prx, "https": prx} if prx else {}),
                    _SafeRedirectHandler(),
                )
                req = urllib.request.Request(safe_url, headers={"User-Agent": WIKI_UA, "Accept": "image/*"})
                with opener.open(req, timeout=10.0) as resp:
                    if getattr(resp, "status", 200) != 200:
                        continue
                    data = bytearray()
                    while len(data) <= MAX_IMAGE_BYTES:
                        chunk = resp.read(8192)
                        if not chunk:
                            break
                        data.extend(chunk)
                    if len(data) > MAX_IMAGE_BYTES or len(data) < 64:
                        continue
                    ext, mime = _detect_image_ext_and_mime(bytes(data[:16]))
                    if not ext:
                        continue
                    out = MEDIA_CACHE_DIR / f"img-{digest}{ext}"
                    with _MEDIA_LOCK:
                        tmp = out.with_suffix(ext + ".tmp")
                        tmp.write_bytes(bytes(data))
                        os.chmod(tmp, 0o600)
                        os.replace(tmp, out)
                        _enforce_media_cache_lru()
                    return out, mime
            except PermissionError:
                raise
            except Exception:
                continue
        return None, ""

    if norm_kind == "video":
        out_mp4 = MEDIA_CACHE_DIR / f"vid-{digest}.mp4"
        if out_mp4.is_file() and out_mp4.stat().st_size > 10_000:
            try:
                os.utime(out_mp4, None)
            except OSError:
                pass
            return out_mp4, "video/mp4"
        path_lower = urllib.parse.urlsplit(safe_url).path.lower()
        if path_lower.endswith((".mp4", ".m4v")):
            proxy_url = detect_local_proxy()
            modes = [proxy_url, None] if proxy_url else [None]
            for prx in modes:
                try:
                    if not prx:
                        _check_direct_dns_safe(safe_url)
                    opener = urllib.request.build_opener(
                        urllib.request.ProxyHandler({"http": prx, "https": prx} if prx else {}),
                        _SafeRedirectHandler(),
                    )
                    req = urllib.request.Request(safe_url, headers={"User-Agent": WIKI_UA})
                    with opener.open(req, timeout=20.0) as resp:
                        if getattr(resp, "status", 200) != 200:
                            continue
                        tmp = out_mp4.with_suffix(".dl.tmp")
                        total = 0
                        with tmp.open("wb") as f:
                            while True:
                                buf = resp.read(65536)
                                if not buf:
                                    break
                                total += len(buf)
                                if total > MAX_VIDEO_BYTES:
                                    raise ValueError("Video exceeds cap")
                                f.write(buf)
                        if total > 10_000:
                            os.chmod(tmp, 0o600)
                            os.replace(tmp, out_mp4)
                            with _MEDIA_LOCK:
                                _enforce_media_cache_lru()
                            return out_mp4, "video/mp4"
                except PermissionError:
                    raise
                except Exception:
                    continue
        if allow_transcode and _TRANSCODE_SEM.acquire(blocking=False):
            src_ext = Path(urllib.parse.urlsplit(safe_url).path).suffix.lower()
            if src_ext not in (".webm", ".ogv", ".ogg", ".mp4", ".m4v", ".mov"):
                src_ext = ".webm"
            raw_src = MEDIA_CACHE_DIR / f"raw-{digest}{src_ext}"
            try:
                # Download source to bounded temp file first so redirect SSRF guard always applies
                proxy_url = detect_local_proxy()
                modes = [proxy_url, None] if proxy_url else [None]
                got_raw = False
                for prx in modes:
                    try:
                        if not prx:
                            _check_direct_dns_safe(safe_url)
                        opener = urllib.request.build_opener(
                            urllib.request.ProxyHandler({"http": prx, "https": prx} if prx else {}),
                            _SafeRedirectHandler(),
                        )
                        req = urllib.request.Request(safe_url, headers={"User-Agent": WIKI_UA})
                        with opener.open(req, timeout=25.0) as resp:
                            if getattr(resp, "status", 200) != 200:
                                continue
                            total = 0
                            with raw_src.open("wb") as f:
                                while True:
                                    buf = resp.read(65536)
                                    if not buf:
                                        break
                                    total += len(buf)
                                    if total > 35 * 1024 * 1024:
                                        raise ValueError("Source video exceeds 35MB cap")
                                    f.write(buf)
                            if total > 10_000:
                                got_raw = True
                                break
                    except PermissionError:
                        raise
                    except Exception:
                        continue
                if got_raw and _transcode_to_mp4(str(raw_src), out_mp4, duration_sec=14):
                    with _MEDIA_LOCK:
                        _enforce_media_cache_lru()
                    return out_mp4, "video/mp4"
            finally:
                try:
                    if raw_src.is_file():
                        raw_src.unlink()
                except OSError:
                    pass
                _TRANSCODE_SEM.release()
        return None, ""

    return None, ""


def load_history_cities() -> List[Any]:
    p = _data_file("world_history_cities.json")
    sp = str(p)
    if _HIST_CITIES_CACHE["path"] == sp and _HIST_CITIES_CACHE["doc"] is not None:
        return _HIST_CITIES_CACHE["doc"]
    if p.is_file():
        try:
            doc = json.loads(p.read_text(encoding="utf-8"))
            if isinstance(doc, list):
                _HIST_CITIES_CACHE["path"] = sp
                _HIST_CITIES_CACHE["doc"] = doc
                return doc
        except (OSError, ValueError):
            pass
    return []


def _pick_safe_wiki_image(page: Dict[str, Any]) -> str:
    thumb = page.get("thumbnail") or {}
    orig = page.get("originalimage") or {}
    t_src = str(thumb.get("source") or "")
    o_src = str(orig.get("source") or "")
    o_w = int(orig.get("width") or 0)
    if o_src and 320 <= o_w <= 1400 and o_src.lower().endswith((".jpg", ".jpeg", ".png", ".webp")):
        return o_src
    if t_src:
        if o_w > 960 and ("/320px-" in t_src or "/330px-" in t_src or "/220px-" in t_src or "/250px-" in t_src):
            upgraded = re.sub(r"/(?:220|250|320|330)px-", "/960px-", t_src, count=1)
            return upgraded
        return t_src
    return o_src if o_src.lower().endswith((".jpg", ".jpeg", ".png", ".webp")) else ""


def _resolve_mystery_landmark_images(dossiers: List[Dict[str, Any]]) -> Dict[str, str]:
    now = time.time()
    cache_path = CACHE_DIR / "mystery_landmark_images.json"
    if _MYSTERY_IMG_MEM["ts"] is not None and (now - float(_MYSTERY_IMG_MEM["ts"])) < 86400 * 7 and _MYSTERY_IMG_MEM["map"]:
        return dict(_MYSTERY_IMG_MEM["map"])
    cached = _read_cache(cache_path)
    if cached and isinstance(cached.get("images"), dict) and (now - float(cached.get("ts") or 0)) < 86400 * 7:
        _MYSTERY_IMG_MEM["ts"] = float(cached.get("ts") or now)
        _MYSTERY_IMG_MEM["map"] = dict(cached["images"])
        return dict(cached["images"])

    titles_needed: Dict[str, List[str]] = {}
    for d in dossiers:
        did = str(d.get("id") or "")
        wiki_t = _MYSTERY_WIKI_MAP.get(did)
        if wiki_t:
            titles_needed.setdefault(wiki_t, []).append(did)

    all_titles = list(titles_needed.keys())
    img_map: Dict[str, str] = {}
    for start in range(0, len(all_titles), 45):
        batch = all_titles[start : start + 45]
        url = (
            "https://en.wikipedia.org/w/api.php?action=query&redirects=1&prop=pageimages"
            "&piprop=thumbnail&pithumbsize=960&format=json&titles="
            + urllib.parse.quote("|".join(batch))
        )
        doc = _fetch_wiki_json(url, timeout=9.0, max_bytes=512 * 1024)
        if not doc:
            continue
        q = doc.get("query") or {}
        norm_map: Dict[str, str] = {}
        for item in (q.get("normalized") or []):
            norm_map[str(item.get("to") or "")] = str(item.get("from") or "")
        redir_map: Dict[str, str] = {}
        for item in (q.get("redirects") or []):
            redir_map[str(item.get("to") or "")] = str(item.get("from") or "")
        for pg in ((q.get("pages") or {}).values()):
            src = str(((pg.get("thumbnail") or {}).get("source")) or "")
            if not src:
                continue
            try:
                validate_media_proxy_url(src)
            except PermissionError:
                continue
            cur = str(pg.get("title") or "")
            seen_names = {cur}
            # Walk back redirects & normalizations
            for _ in range(4):
                nxt = redir_map.get(cur) or norm_map.get(cur)
                if not nxt or nxt in seen_names:
                    break
                seen_names.add(nxt)
                cur = nxt
            proxy_href = _media_proxy_href(src, "image")
            for nm in seen_names:
                for did in titles_needed.get(nm, []):
                    img_map[did] = proxy_href

    if img_map:
        _write_cache_atomic(cache_path, {"ts": now, "images": img_map})
        _MYSTERY_IMG_MEM["ts"] = now
        _MYSTERY_IMG_MEM["map"] = dict(img_map)
    return img_map


def _clean_history_text(s: str) -> str:
    txt = re.sub(r"[（(][^（）()]{0,12}[语語]：\s*[）)]", "", s or "")
    txt = re.sub(r"[（(]\s*[）)]", "", txt)
    return _WS_RE.sub(" ", txt).strip()


def _is_pure_date_page(title: str) -> bool:
    t = (title or "").strip()
    return bool(re.fullmatch(r"(?:前|公元前)?\d+年|\d+月\d+日|\d+", t))


def _format_year_label(year: int) -> str:
    if year < 0:
        return f"公元前 {abs(year)} 年"
    return f"{year} 年"


def _search_commons_video(query: str) -> Optional[str]:
    url = (
        "https://commons.wikimedia.org/w/api.php?action=query&generator=search&gsrnamespace=6"
        "&gsrlimit=12&prop=imageinfo&iiprop=url|size|mime|mediatype&format=json&gsrsearch="
        + urllib.parse.quote(query)
    )
    doc = _fetch_wiki_json(url, timeout=8.0, max_bytes=384 * 1024)
    if not doc:
        return None
    pages = ((doc.get("query") or {}).get("pages") or {})
    candidates: List[Tuple[int, str]] = []
    for pg in pages.values():
        ii = (pg.get("imageinfo") or [{}])[0]
        sz = int(ii.get("size") or 0)
        mime = str(ii.get("mime") or "").lower()
        vurl = str(ii.get("url") or "").split("?")[0]
        low_url = vurl.lower()
        if any(bt in low_url for bt in _BLOCKED_VIDEO_TERMS):
            continue
        if not vurl or sz <= 50_000 or sz > 35 * 1024 * 1024:
            continue
        if not any(m in mime for m in ("video/", "application/ogg")):
            continue
        try:
            validate_media_proxy_url(vurl)
        except PermissionError:
            continue
        candidates.append((sz, vurl))
    if not candidates:
        return None
    candidates.sort(key=lambda x: x[0])
    return candidates[0][1]


def _resolve_direct_article_videos(events_out: List[Dict[str, Any]]) -> Dict[str, str]:
    """Batch-check Wikipedia articles referenced by events for genuine article-owned .webm/.ogv videos."""
    zh_titles: Dict[str, List[str]] = {}
    en_titles: Dict[str, List[str]] = {}
    for ev in events_out:
        ev_id = str(ev.get("id") or "")
        st = str(ev.get("subject_title") or "").strip()
        eh = str(ev.get("_en_hint") or "").strip()
        if st and not _is_pure_date_page(st):
            if eh:
                en_titles.setdefault(eh, []).append(ev_id)
            else:
                zh_titles.setdefault(st, []).append(ev_id)

    matched_files: Dict[str, List[str]] = {}
    for host, mapping in (("zh.wikipedia.org", zh_titles), ("en.wikipedia.org", en_titles)):
        names = list(mapping.keys())
        for start in range(0, len(names), 25):
            batch = names[start : start + 25]
            u = (
                f"https://{host}/w/api.php?action=query&prop=images&imlimit=100&format=json&titles="
                + urllib.parse.quote("|".join(batch))
            )
            doc = _fetch_wiki_json(u, timeout=8.0, max_bytes=384 * 1024)
            if not doc:
                continue
            q = doc.get("query") or {}
            norm_map = {str(x.get("to") or ""): str(x.get("from") or "") for x in (q.get("normalized") or [])}
            for pg in ((q.get("pages") or {}).values()):
                ptitle = str(pg.get("title") or "")
                origin_title = norm_map.get(ptitle, ptitle)
                ev_ids = mapping.get(origin_title) or mapping.get(ptitle) or []
                if not ev_ids:
                    continue
                for im in (pg.get("images") or []):
                    ftitle = str(im.get("title") or "")
                    low = ftitle.lower()
                    if not low.endswith((".webm", ".ogv")):
                        continue
                    if any(bt in low for bt in _BLOCKED_VIDEO_TERMS):
                        continue
                    if any(skip in low for skip in ("pronunciation", "anthem", "spoken", "logo", "icon")):
                        continue
                    matched_files.setdefault(ftitle, []).extend(ev_ids)
                    break

    if not matched_files:
        return {}

    out: Dict[str, str] = {}
    ftitles = list(matched_files.keys())[:10]
    u_info = (
        "https://commons.wikimedia.org/w/api.php?action=query&prop=imageinfo"
        "&iiprop=url|size|mime&format=json&titles="
        + urllib.parse.quote("|".join(ftitles))
    )
    info_doc = _fetch_wiki_json(u_info, timeout=8.0, max_bytes=256 * 1024)
    if not info_doc:
        return {}
    for pg in ((info_doc.get("query") or {}).get("pages") or {}).values():
        ft = str(pg.get("title") or "")
        ii = (pg.get("imageinfo") or [{}])[0]
        sz = int(ii.get("size") or 0)
        mime = str(ii.get("mime") or "").lower()
        vurl = str(ii.get("url") or "").split("?")[0]
        if not vurl or sz <= 50_000 or sz > 35 * 1024 * 1024:
            continue
        if not any(m in mime for m in ("video/", "application/ogg")):
            continue
        try:
            validate_media_proxy_url(vurl)
        except PermissionError:
            continue
        for ev_id in matched_files.get(ft, []):
            out.setdefault(ev_id, vurl)
    return out


def _history_cache_path(month: int, day: int) -> Path:
    return CACHE_DIR / f"history_today_{month:02d}_{day:02d}.json"


def collect_history_today(month: int, day: int) -> Dict[str, Any]:
    mm = max(1, min(12, int(month)))
    dd = max(1, min(31, int(day)))
    now_iso = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    now_year = dt.datetime.now(dt.timezone(dt.timedelta(hours=8))).year

    hist_cities = load_history_cities()
    geo = load_geography_base()
    combined_gaz = list(hist_cities) + list(geo.get("gazetteer") or [])

    zh_sel_url = f"https://zh.wikipedia.org/api/rest_v1/feed/onthisday/selected/{mm:02d}/{dd:02d}"
    zh_ev_url = f"https://zh.wikipedia.org/api/rest_v1/feed/onthisday/events/{mm:02d}/{dd:02d}"
    en_sel_url = f"https://en.wikipedia.org/api/rest_v1/feed/onthisday/selected/{mm:02d}/{dd:02d}"

    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
        f_zs = pool.submit(_fetch_wiki_json, zh_sel_url)
        f_ze = pool.submit(_fetch_wiki_json, zh_ev_url)
        f_es = pool.submit(_fetch_wiki_json, en_sel_url)
        zs_doc = f_zs.result() or {}
        ze_doc = f_ze.result() or {}
        es_doc = f_es.result() or {}

    raw_items: List[Dict[str, Any]] = []
    for src_tag, doc, key, is_zh in (
        ("zh_sel", zs_doc, "selected", True),
        ("zh_ev", ze_doc, "events", True),
        ("en_sel", es_doc, "selected", False),
    ):
        for idx, ev in enumerate(doc.get(key) or []):
            yr = ev.get("year")
            if not isinstance(yr, int):
                continue
            txt = _clean_history_text(str(ev.get("text") or ""))
            if len(txt) < 8:
                continue
            pages = [p for p in (ev.get("pages") or []) if isinstance(p, dict)]
            subj = None
            coord_page = None
            img_page = None
            page_qids: List[str] = []
            page_titles: List[str] = []
            for p in pages:
                tnorm = str(((p.get("titles") or {}).get("normalized")) or p.get("title") or "")
                if _is_pure_date_page(tnorm):
                    continue
                if tnorm:
                    page_titles.append(tnorm)
                qid = str(p.get("wikibase_item") or "").strip()
                if qid and qid not in page_qids:
                    page_qids.append(qid)
                if subj is None:
                    subj = p
                if coord_page is None and isinstance(p.get("coordinates"), dict):
                    coord_page = p
                if img_page is None and (p.get("thumbnail") or p.get("originalimage")):
                    img_page = p
            raw_items.append({
                "src_tag": src_tag,
                "is_zh": is_zh,
                "priority": 0 if src_tag == "zh_sel" else (1 if src_tag == "en_sel" else 2),
                "year": yr,
                "text": txt,
                "subj": subj,
                "coord_page": coord_page,
                "img_page": img_page,
                "page_qids": page_qids,
                "page_titles": page_titles,
                "raw_idx": idx,
            })

    # Translate EN selected texts cleanly (cap at 18 so refresh stays brisk)
    en_texts = [it["text"][:160] for it in raw_items if not it["is_zh"]][:18]
    en_tr_map = translate_titles_zh(en_texts, timeout=5.5) if en_texts else {}

    events_out: List[Dict[str, Any]] = []
    seen_keys = set()
    for it in sorted(raw_items, key=lambda x: (x["priority"], -x["year"], x["raw_idx"])):
        yr = it["year"]
        txt = it["text"]
        if not it["is_zh"]:
            tr = en_tr_map.get(txt[:160], "")
            if tr and not _needs_zh_translation(tr):
                txt = tr
            else:
                continue
        dedup_key = (yr, re.sub(r"[^a-z0-9\u4e00-\u9fff]+", "", txt.lower())[:14])
        if dedup_key in seen_keys:
            continue

        subj = it["subj"] or {}
        coord_pg = it["coord_page"]
        img_pg = it["img_page"] or subj
        subj_title = _clean_history_text(str(((subj.get("titles") or {}).get("normalized")) or subj.get("title") or ""))
        subj_extract = _clean_history_text(str(subj.get("extract") or ""))
        if not it["is_zh"]:
            subj_extract = ""

        # Prefer the event and main page. Keep precise coordinates for matching
        # landmarks but never attach a distant secondary page to a title match.
        seed = f"hist-{mm}-{dd}-{yr}-{it['raw_idx']}"
        lat, lon, flag, loc_zh = geolocate_text(txt, combined_gaz, seed, subject=subj_title, summary=subj_extract)
        coords = (coord_pg or {}).get("coordinates") or {}
        x, y = coords.get("lat"), coords.get("lon")
        if isinstance(x, (int, float)) and isinstance(y, (int, float)):
            if lat is None or (abs(x - lat) <= 1 and abs(y - lon) <= 1):
                lat, lon = round(x, 4), round(y, 4)
                if loc_zh == "全球":
                    loc_zh = subj_title[:16] or "历史现场"
        if lat is None or lon is None:
            continue

        img_src = _pick_safe_wiki_image(img_pg) if isinstance(img_pg, dict) else ""
        if img_src:
            try:
                validate_media_proxy_url(img_src)
            except PermissionError:
                img_src = ""
        image_url = _media_proxy_href(img_src, "image") if img_src else None

        low_comb = (txt + " " + subj_title + " " + subj_extract).lower()
        is_east_asia = any(k in (txt + subj_title + loc_zh) for k in _EAST_ASIA_KWS)
        if yr < 1900:
            category = "ancient"
        elif any(k in low_comb for k in _CULTURE_SCI_KWS):
            category = "culture_sci"
        elif is_east_asia:
            category = "east_asia"
        else:
            category = "modern"

        yr_lbl = _format_year_label(yr)
        years_ago = max(0, now_year - yr) if yr > 0 else (now_year + abs(yr))
        p1 = f"{yr_lbl} {mm}月{dd}日（距今约 {years_ago} 年），{txt}"
        p2 = subj_extract[:360] if (subj_extract and len(subj_extract) >= 24) else f"该事件发生于{loc_zh}一带，是 {mm}月{dd}日 全球历史进程中的重要节点。"
        p3 = f"地理坐标：{loc_zh}（{lat:+.2f}°, {lon:+.2f}°）。"
        story = f"{p1}\n\n{p2}\n\n{p3}"

        short_title = txt[:44] + ("…" if len(txt) > 44 else "")
        ev_id = f"ht-{mm:02d}{dd:02d}-{yr}-{hashlib.sha1(txt.encode('utf-8')).hexdigest()[:6]}"
        events_out.append({
            "id": ev_id,
            "month": mm,
            "day": dd,
            "year": yr,
            "year_label": yr_lbl,
            "years_ago": years_ago,
            "category": category,
            "is_east_asia": is_east_asia,
            "country_flag": flag,
            "location_zh": loc_zh,
            "lat": lat,
            "lon": lon,
            "title": short_title,
            "subject_title": subj_title or loc_zh,
            "story": story,
            "image_url": image_url,
            "video_url": None,
            "audio_url": None,
            "media_type": "image" if image_url else "text",
            "source": "Wikimedia OnThisDay",
            "_en_hint": str(((it["subj"] or {}).get("titles") or {}).get("normalized") or "") if not it["is_zh"] else "",
            "_qids": it.get("page_qids") or [],
            "_ptitles": it.get("page_titles") or [],
        })
        seen_keys.add(dedup_key)
        if len(events_out) >= 56:
            break

    # Attach archival MP4 clips STRICTLY when matched to the exact article or exact event QID/proper noun ("宁缺毋滥")
    transcoded_count = 0
    used_vid_urls = set()
    # Pass A: direct Wikipedia article-owned .webm/.ogv videos
    direct_vmap = _resolve_direct_article_videos(events_out)
    for ev in events_out:
        if transcoded_count >= MAX_TRANSCODE_PER_CYCLE:
            break
        raw_vurl = direct_vmap.get(ev["id"])
        if not raw_vurl or raw_vurl in used_vid_urls:
            continue
        try:
            cached_p, _ = fetch_or_cache_media(raw_vurl, kind="video", allow_transcode=True)
        except (PermissionError, OSError, ValueError):
            cached_p = None
        if cached_p is not None:
            ev["video_url"] = _media_proxy_href(raw_vurl, "video")
            ev["media_type"] = "video"
            ev["source"] = "Wikimedia Commons Archive"
            used_vid_urls.add(raw_vurl)
            transcoded_count += 1

    # Pass B: strict curated event proper-noun / QID + year window match (NO forced fallback!)
    for _, (yr_min, yr_max), allowed_qids, exact_nouns, raw_vurl in _STRICT_CURATED_EVENT_VIDEOS:
        if transcoded_count >= MAX_TRANSCODE_PER_CYCLE:
            break
        if raw_vurl in used_vid_urls:
            continue
        target_ev = None
        for ev in events_out:
            if ev.get("video_url"):
                continue
            ev_year = int(ev.get("year") or 0)
            if not (yr_min <= ev_year <= yr_max):
                continue
            ev_qids = set(ev.get("_qids") or [])
            noun_blob = " ".join([
                str(ev.get("title") or ""),
                str(ev.get("subject_title") or ""),
                " ".join(ev.get("_ptitles") or []),
            ]).lower()
            if (ev_qids & allowed_qids) or any(n.lower() in noun_blob for n in exact_nouns):
                target_ev = ev
                break
        if target_ev is None:
            continue
        try:
            cached_p, _ = fetch_or_cache_media(raw_vurl, kind="video", allow_transcode=True)
        except (PermissionError, OSError, ValueError):
            cached_p = None
        if cached_p is not None:
            target_ev["video_url"] = _media_proxy_href(raw_vurl, "video")
            target_ev["media_type"] = "video"
            target_ev["source"] = "Wikimedia Commons Archive"
            used_vid_urls.add(raw_vurl)
            transcoded_count += 1

    # Remove internal helper hints & order featured multimodal items first
    for ev in events_out:
        ev.pop("_en_hint", None)
        ev.pop("_qids", None)
        ev.pop("_ptitles", None)
    events_out.sort(
        key=lambda e: (
            0 if e["media_type"] == "video" else (1 if e["image_url"] else 2),
            -e["year"],
        )
    )

    # Cross-century geodesic arcs linking notable events chronologically
    chrono_pool = sorted([e for e in events_out if e["image_url"] or e["video_url"]], key=lambda e: e["year"])
    if len(chrono_pool) < 6:
        chrono_pool = sorted(events_out, key=lambda e: e["year"])
    chrono_arcs: List[Dict[str, Any]] = []
    step = max(1, len(chrono_pool) // 16)
    selected_chain = chrono_pool[::step][:17]
    for i in range(len(selected_chain) - 1):
        a = selected_chain[i]
        b = selected_chain[i + 1]
        if abs(a["lat"] - b["lat"]) < 0.8 and abs(a["lon"] - b["lon"]) < 0.8:
            continue
        chrono_arcs.append({
            "id": f"ca-{i}-{a['id'][:10]}",
            "from_lat": a["lat"],
            "from_lon": a["lon"],
            "to_lat": b["lat"],
            "to_lon": b["lon"],
            "category": "finance" if a["category"] == "ancient" else ("maritime" if a["video_url"] else "aviation"),
            "severity": "high" if (a["video_url"] or b["video_url"]) else "medium",
            "label": f"{a['year_label']} → {b['year_label']}",
        })

    counts = {
        "total": len(events_out),
        "with_image": sum(1 for e in events_out if e.get("image_url")),
        "with_video": sum(1 for e in events_out if e.get("video_url")),
        "ancient": sum(1 for e in events_out if e["category"] == "ancient"),
        "east_asia": sum(1 for e in events_out if e["is_east_asia"]),
        "culture_sci": sum(1 for e in events_out if e["category"] == "culture_sci"),
        "modern": sum(1 for e in events_out if e["category"] == "modern"),
    }

    has_live = bool(events_out)
    cache_path = _history_cache_path(mm, dd)
    if not has_live:
        cached = _read_cache(cache_path)
        if cached:
            cached["stale"] = True
            return cached

    payload: Dict[str, Any] = {
        "ok": True,
        "stale": not has_live,
        "collector_mode": "local-autonomous",
        "month": mm,
        "day": dd,
        "date_label": f"{mm}月{dd}日",
        "updated_at": now_iso,
        "counts": counts,
        "geo_policy": "title-first-v1",
        "chrono_arcs": chrono_arcs,
        "events": events_out,
    }
    if has_live:
        _write_cache_atomic(cache_path, payload)
    with _HISTORY_LOCK:
        _HISTORY_MEM[f"{mm:02d}-{dd:02d}"] = (time.monotonic(), payload)
    return payload


def get_history_today(month: Optional[int] = None, day: Optional[int] = None, force: bool = False) -> Dict[str, Any]:
    ensure_background_daemon()
    now_cn = dt.datetime.now(dt.timezone(dt.timedelta(hours=8)))
    mm = max(1, min(12, int(month if month is not None else now_cn.month)))
    dd = max(1, min(31, int(day if day is not None else now_cn.day)))
    key = f"{mm:02d}-{dd:02d}"
    if not force:
        with _HISTORY_LOCK:
            hit = _HISTORY_MEM.get(key)
            if hit is not None and (time.monotonic() - hit[0]) < 43200.0:
                return hit[1]
        cached = _read_cache(_history_cache_path(mm, dd))
        if cached is not None and cached.get("geo_policy") == "title-first-v1":
            with _HISTORY_LOCK:
                _HISTORY_MEM[key] = (time.monotonic(), cached)
            return cached
    return collect_history_today(mm, dd)


def get_world_pulse(force: bool = False) -> Dict[str, Any]:
    ensure_background_daemon()
    if not force:
        with _WP_LOCK:
            if _WP_MEM["payload"] is not None:
                return _WP_MEM["payload"]
        cached = _read_cache(_wp_cache_path())
        if cached is not None:
            with _WP_LOCK:
                _WP_MEM["ts"] = time.monotonic()
                _WP_MEM["payload"] = cached
            return cached
    return collect_world_pulse()


def get_mystery_atlas(force: bool = False) -> Dict[str, Any]:
    ensure_background_daemon()
    if not force:
        with _MA_LOCK:
            if _MA_MEM["payload"] is not None:
                return _MA_MEM["payload"]
        cached = _read_cache(_ma_cache_path())
        if cached is not None:
            with _MA_LOCK:
                _MA_MEM["ts"] = time.monotonic()
                _MA_MEM["payload"] = cached
            return cached
    return collect_mystery_atlas()


def _daemon_loop() -> None:
    while True:
        try:
            collect_world_pulse()
        except Exception:
            pass
        try:
            collect_mystery_atlas()
        except Exception:
            pass
        try:
            now_cn = dt.datetime.now(dt.timezone(dt.timedelta(hours=8)))
            collect_history_today(now_cn.month, now_cn.day)
        except Exception:
            pass
        time.sleep(max(120, REFRESH_INTERVAL_SEC))


def ensure_background_daemon() -> None:
    global _DAEMON_STARTED
    if os.environ.get("PYTEST_CURRENT_TEST") or os.environ.get("CINEMA_DISABLE_BG_COLLECTOR") == "1":
        return
    with _DAEMON_LOCK:
        if _DAEMON_STARTED:
            return
        _DAEMON_STARTED = True
        t = threading.Thread(target=_daemon_loop, name="home-world-collector", daemon=True)
        t.start()


if __name__ == "__main__":
    wp = collect_world_pulse()
    ma = collect_mystery_atlas()
    print(json.dumps({
        "proxy": detect_local_proxy() or "direct",
        "world_pulse": {
            "ok": wp["ok"], "stale": wp["stale"], "total_points": wp["total_points"],
            "live_news": len(wp["live_news"]), "markets": len(wp["markets"]),
            "chokepoints": len(wp["chokepoints"]), "recent_quakes": len(wp["recent_quakes"]),
            "macro_verdict": wp["macro_verdict"],
        },
        "mystery_atlas": {
            "ok": ma["ok"], "stale": ma["stale"], "total_dossiers": ma["total_dossiers"],
            "counts": ma["counts"], "live_counts": ma["live_counts"], "space_weather": ma["space_weather"],
        },
    }, ensure_ascii=False, indent=2))
