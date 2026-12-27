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

import argparse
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


CST_TZ = dt.timezone(dt.timedelta(hours=8))


def _now_utc() -> dt.datetime:
    return dt.datetime.now(dt.timezone.utc)


def _now_cst() -> dt.datetime:
    return dt.datetime.now(CST_TZ)


def format_cst_live_label(now_cst: Optional[dt.datetime] = None) -> str:
    cn = now_cst or _now_cst()
    return f"今日 {cn.month}月{cn.day}日 · 更新于 {cn.strftime('%H:%M')}"


def _file_mtime(path: Path) -> float:
    try:
        return path.stat().st_mtime if path.is_file() else 0.0
    except OSError:
        return 0.0


def load_runtime_config() -> Dict[str, Any]:
    candidates: List[Path] = []
    env_cfg = os.environ.get("CHATCINEMA_CONFIG", "").strip()
    if env_cfg:
        candidates.append(Path(env_cfg))
    candidates.append(Path.home() / ".config" / "fleetops" / "world_collector.json")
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
    or _RUNTIME_CFG.get("refresh_interval_sec")
    or _SERVER_CFG.get("refresh_interval_sec")
    or 7200
)


def _default_data_dir() -> Path:
    here_data = Path(__file__).resolve().parent / "data"
    if here_data.is_dir():
        return here_data
    parent_data = Path(__file__).resolve().parent.parent / "data"
    if parent_data.is_dir():
        return parent_data
    fleet_data = Path.home() / "FleetOps" / "data"
    if fleet_data.is_dir():
        return fleet_data
    return here_data


def _default_cache_dir() -> Path:
    fleet_data = Path.home() / "FleetOps" / "data"
    if fleet_data.is_dir():
        return fleet_data / "cache"
    return Path.home() / ".cache" / "chatcinema" / "world-pulse"


DATA_DIR = Path(os.environ.get("HOME_COLLECTOR_DATA_DIR", str(_default_data_dir())))
CACHE_DIR = Path(os.environ.get("HOME_COLLECTOR_CACHE_DIR", str(_default_cache_dir())))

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
_WP_MEM: Dict[str, Any] = {"ts": 0.0, "mtime": 0.0, "month_day": "", "payload": None}

_MA_LOCK = threading.Lock()
_MA_MEM: Dict[str, Any] = {"ts": 0.0, "mtime": 0.0, "rotation_date": "", "payload": None}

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
    ("全球48h异象速报", "https://news.google.com/rss/search?q=(UFO+OR+UAP+OR+fireball+OR+meteor+OR+mysterious+lights)+when:2d&hl=en-US&gl=US&ceid=US:en", "ufo", False, 6),
    ("华语新采奇闻", "https://news.google.com/rss/search?q=(%E4%B8%8D%E6%98%8E%E9%A3%9E%E8%A1%8C%E7%89%A9+OR+%E7%81%AB%E6%B5%81%E6%98%9F+OR+%E5%BC%82%E8%B1%A1+OR+%E6%80%AA%E8%B0%88)+when:3d&hl=zh-TW&gl=TW&ceid=TW:zh-Hant", "ufo", True, 6),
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
    "lottery", "winning numbers", "pick 3", "pick 4", "powerball",
    "mega millions", "jackpot", "whisky", "whiskey", "彩票", "中奖号码",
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
        Path.home() / "FleetOps" / "data" / filename,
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
    explicit = (
        os.environ.get("CINEMA_LOCAL_PROXY")
        or str(cfg.get("local_proxy") or scfg.get("local_proxy") or "")
    ).strip()
    candidates: List[str] = []
    if explicit:
        candidates.append(explicit)
    env_cands = os.environ.get("CINEMA_PROXY_CANDIDATES", "").strip()
    cfg_cands = cfg.get("proxy_candidates") if isinstance(cfg.get("proxy_candidates"), list) else scfg.get("proxy_candidates")
    if env_cands:
        candidates.extend([c.strip() for c in env_cands.split(",") if c.strip()])
    elif isinstance(cfg_cands, list):
        candidates.extend([str(c).strip() for c in cfg_cands if str(c).strip()])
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


def _polish_zh_via_light_llm(todo: List[str], timeout: float = 3.8) -> Dict[str, str]:
    """Optional OpenAI-compatible lightweight local/cluster LLM translator when configured."""
    cfg = load_runtime_config()
    scfg = cfg.get("server") if isinstance(cfg.get("server"), dict) else {}
    endpoint = (
        os.environ.get("CHATCINEMA_LIGHT_LLM_URL")
        or str(cfg.get("light_llm_url") or scfg.get("light_llm_url") or "")
    ).strip()
    if not endpoint or not todo:
        return {}
    model = (
        os.environ.get("CHATCINEMA_LIGHT_LLM_MODEL")
        or str(cfg.get("light_llm_model") or scfg.get("light_llm_model") or "qwen2.5-7b-instruct")
    ).strip()
    batch = todo[:16]
    prompt = (
        "请将以下国际新闻或天象目击标题逐行翻译为简洁流畅的现代中文（保留编号，每行一条，不加解释）：\n"
        + "\n".join(f"{idx + 1}. {item}" for idx, item in enumerate(batch))
    )
    body = json.dumps({
        "model": model,
        "temperature": 0.1,
        "max_tokens": 900,
        "messages": [{"role": "user", "content": prompt}],
    }).encode("utf-8")
    try:
        req = urllib.request.Request(
            endpoint,
            data=body,
            headers={"Content-Type": "application/json", "Accept": "application/json"},
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            if getattr(resp, "status", 200) != 200:
                return {}
            doc = json.loads(resp.read(131072).decode("utf-8", errors="replace"))
        content = str((((doc.get("choices") or [{}])[0].get("message") or {}).get("content")) or "")
        lines = [re.sub(r"^\s*\d+[\.、\)\s]+", "", ln).strip() for ln in content.splitlines() if ln.strip()]
        if len(lines) != len(batch):
            return {}
        return {orig: zh for orig, zh in zip(batch, lines) if zh}
    except Exception:
        return {}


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

    if todo:
        llm_hits = _polish_zh_via_light_llm(todo, timeout=min(4.0, timeout))
        if llm_hits:
            with _TR_LOCK:
                for orig, zh in llm_hits.items():
                    result[orig] = zh
                    if len(_TR_CACHE) >= _TR_CACHE_MAX:
                        _TR_CACHE.clear()
                    _TR_CACHE[orig] = zh
            todo = [t for t in todo if t not in llm_hits]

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


def _parse_utc_timestamp_ms(raw_ts: str) -> int:
    txt = (raw_ts or "").strip()
    if not txt:
        return 0
    for fmt in ("%Y-%m-%d %H:%M:%S.%f", "%Y-%m-%d %H:%M:%S", "%Y-%m-%dT%H:%M:%SZ", "%Y%m%dT%H%M%SZ"):
        try:
            parsed = dt.datetime.strptime(txt, fmt).replace(tzinfo=dt.timezone.utc)
            return int(parsed.timestamp() * 1000)
        except ValueError:
            continue
    return _parse_pub_ms(txt)


def _fetch_nasa_fireballs() -> List[Dict[str, Any]]:
    raw = _fetch_url_bytes("https://ssd-api.jpl.nasa.gov/fireball.api?limit=10&req-loc=true", timeout=7.0, max_bytes=131072)
    if not raw:
        return []
    out: List[Dict[str, Any]] = []
    now_ms = int(time.time() * 1000)
    cutoff_48h = now_ms - 48 * 3600 * 1000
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
            pub_ms = _parse_utc_timestamp_ms(date_str)
            is_fresh_48h = bool(pub_ms > 0 and pub_ms >= cutoff_48h)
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
                "is_new": is_fresh_48h,
                "badge_label": "NEW · 今日新采" if is_fresh_48h else "LIVE · NASA",
                "published_ms": pub_ms,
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


_NOAA_VALID_TO_RE = re.compile(r"Valid\s+To:\s*(\d{4}\s+[A-Za-z]{3}\s+\d{1,2}\s+\d{4})\s*UTC", re.I)
_NOAA_KINDEX_RE = re.compile(r"K-index\s+of\s+(\d+(?:\.\d+)?)", re.I)
_NOAA_GSCALE_RE = re.compile(r"\b(G[1-5])\b")


def _summarize_noaa_alert_zh(msg: str, kp_val: Optional[float], scale: str) -> str:
    """Convert raw English NOAA SWPC alert blocks into concise, fluent Chinese."""
    low = (msg or "").lower()
    m_k = _NOAA_KINDEX_RE.search(msg or "")
    m_g = _NOAA_GSCALE_RE.search(msg or "")
    g_tag = f"（{m_g.group(1)} 级）" if m_g else ""
    if m_k:
        k_num = m_k.group(1)
        if "warning" in low or "watch" in low:
            return f"NOAA 空间天气预警：预计行星地磁指数达 Kp {k_num}{g_tag}，高纬极光带活跃"
        return f"NOAA 实时磁暴警报：地磁指数突破 Kp {k_num}{g_tag}，极区短波与极光增强"
    if "electron" in low:
        return "NOAA 空间天气通报：地球同步轨道高能电子通量上升，卫星表面充电常规监测中"
    if "proton" in low:
        return "NOAA 太阳质子事件预警：高纬极区电离层吸收增强，极地航线短波通信注意扰动"
    if "radio blackout" in low or "x-ray" in low:
        return "NOAA 太阳耀斑电离层通报：向阳面高频无线电出现短暂衰减，地磁层持续监测中"
    if _CJK_RE.search(msg or ""):
        return _WS_RE.sub(" ", msg).strip()[:96]
    kp_disp = f"Kp {kp_val:.2f}" if isinstance(kp_val, (int, float)) else scale
    return f"NOAA 空间天气活跃通报：当前{scale}（{kp_disp}），高纬磁层扰动监测中"


def _is_noaa_alert_active(alert_obj: Dict[str, Any], now_ms: int, kp_val: Optional[float]) -> bool:
    msg = str(alert_obj.get("message") or "").strip()
    if not msg or "CANCEL" in msg.upper():
        return False
    m_vt = _NOAA_VALID_TO_RE.search(msg)
    if m_vt:
        try:
            vt_dt = dt.datetime.strptime(m_vt.group(1), "%Y %b %d %H%M").replace(tzinfo=dt.timezone.utc)
            if int(vt_dt.timestamp() * 1000) < now_ms:
                return False
        except ValueError:
            pass
    issue_raw = str(alert_obj.get("issue_datetime") or "").strip()
    if issue_raw:
        issue_ms = _parse_utc_timestamp_ms(issue_raw)
        if issue_ms <= 0:
            return False
        age_hours = (now_ms - issue_ms) / 3_600_000.0
        if age_hours > 24.0:
            return False
        # Automatically clear subsided geomagnetic storm alerts older than 6h once live Kp returns below 4.0
        if age_hours > 6.0 and isinstance(kp_val, (int, float)) and kp_val < 4.0 and "k-index" in msg.lower():
            return False
    elif isinstance(kp_val, (int, float)) and kp_val < 4.0 and "k-index" in msg.lower():
        return False
    return True


def _fetch_noaa_space_weather() -> Tuple[Dict[str, Any], Optional[Dict[str, Any]]]:
    now_utc = _now_utc()
    now_iso = now_utc.strftime("%Y-%m-%dT%H:%M:%SZ")
    now_ms = int(now_utc.timestamp() * 1000)
    sw: Dict[str, Any] = {
        "kp": None,
        "scale": "离线",
        "alert_summary": "暂未获取到 NOAA 最新空间天气简报",
        "active_alerts": 0,
        "updated_at": now_iso,
    }
    beacon: Optional[Dict[str, Any]] = None
    kp_val: Optional[float] = None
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

    active_zh_alert = ""
    raw_al = _fetch_url_bytes("https://services.swpc.noaa.gov/products/alerts.json", timeout=6.5, max_bytes=131072)
    if raw_al:
        try:
            alerts = json.loads(raw_al.decode("utf-8", errors="replace"))
            if isinstance(alerts, list):
                fresh_alerts = [a for a in alerts[:16] if isinstance(a, dict) and _is_noaa_alert_active(a, now_ms, kp_val)]
                sw["active_alerts"] = len(fresh_alerts)
                if fresh_alerts:
                    active_zh_alert = _summarize_noaa_alert_zh(str(fresh_alerts[0].get("message") or ""), kp_val, str(sw["scale"]))
        except Exception:
            pass

    if active_zh_alert:
        sw["alert_summary"] = active_zh_alert
    elif sw["kp"] is not None:
        sw["alert_summary"] = f"地球磁层当前{sw['scale']}（实测 Kp {sw['kp']:.2f}）· 近 24 小时无活跃磁暴警报"

    if sw["kp"] is not None or active_zh_alert:
        kp_txt = f"Kp {sw['kp']}" if sw["kp"] is not None else "活跃预警"
        is_storm_new = bool(isinstance(kp_val, (int, float)) and kp_val >= 4.5)
        beacon = {
            "id": "live-noaa-aurora-oval",
            "region_group": "uap_declassified",
            "beacon_kind": "fireball",
            "is_live": True,
            "is_new": is_storm_new,
            "badge_label": "NEW · 今日新采" if is_storm_new else "LIVE · NOAA",
            "published_ms": now_ms,
            "source": "NOAA SWPC",
            "country_flag": "🌌",
            "location": "北极地磁极光带 · 冰岛/挪威上空",
            "era": str(sw["updated_at"])[:16],
            "threat_tier": f"空间天气 · {sw['scale']}",
            "rating": 4 if (sw["kp"] or 0) >= 5.0 else 3,
            "title": f"地磁态势：{kp_txt}（{sw['scale']}）",
            "taboo": "",
            "lat": 66.5,
            "lon": 14.0,
            "story": (
                f"NOAA SWPC 空间天气中心最新实测地球行星级地磁指数 {kp_txt}，状态评级「{sw['scale']}」。\n\n"
                f"最新通报：{sw['alert_summary']}。"
                f"高纬冰岛、挪威与加拿大夜空可持续观测极光带变化。"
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


def _fetch_gdelt_hotspots(limit: int = 12) -> List[Dict[str, Any]]:
    """Fetch 24h global open-source intelligence headlines from GDELT Doc 2.0 JSON API."""
    url = (
        "https://api.gdeltproject.org/api/v2/doc/doc?"
        "query=(conflict%20OR%20strait%20OR%20summit%20OR%20missile%20OR%20market%20OR%20earthquake)"
        "&mode=ArtList&maxrecords=14&timespan=24h&sort=DateDesc&format=json"
    )
    raw = _fetch_url_bytes(url, timeout=5.5, max_bytes=384 * 1024)
    if not raw:
        return []
    out: List[Dict[str, Any]] = []
    try:
        doc = json.loads(raw.decode("utf-8", errors="replace"))
        for art in (doc.get("articles") or [])[: limit * 2]:
            if not isinstance(art, dict):
                continue
            title = _strip_html(str(art.get("title") or ""))
            if len(title) < 10:
                continue
            low_t = title.lower()
            if any(bad in low_t for bad in _NOISE_WORDS):
                continue
            seen_date = str(art.get("seendate") or "")
            pub_ms = _parse_utc_timestamp_ms(seen_date)
            is_zh = not _needs_zh_translation(title)
            out.append({
                "source": "GDELT 全球开源情报",
                "default_cat": "geopolitics",
                "is_zh": is_zh,
                "raw_title": title[:160],
                "raw_desc": str(art.get("domain") or "")[:80],
                "pub_ms": pub_ms,
                "pub_raw": seen_date[:16],
            })
            if len(out) >= limit:
                break
    except Exception:
        pass
    return out


def _collector_mode_label() -> str:
    return "mac-local-autonomous" if (Path.home() / "FleetOps" / "data").is_dir() else "local-autonomous"


def collect_world_pulse() -> Dict[str, Any]:
    geo = load_geography_base()
    gaz = geo.get("gazetteer") or []
    now_utc = _now_utc()
    now_cn = now_utc.astimezone(CST_TZ)
    now_ms = int(now_utc.timestamp() * 1000)
    now_iso = now_utc.strftime("%Y-%m-%dT%H:%M:%SZ")
    now_short = now_utc.strftime("%m-%d %H:%MZ")

    def _fetch_rss_task(spec: Tuple[str, str, str, bool, int]) -> List[Dict[str, Any]]:
        lbl, url, cat, is_zh, lim = spec
        return _parse_rss_generic(_fetch_url_bytes(url, timeout=6.5, max_bytes=512 * 1024), lbl, cat, is_zh, lim)

    raw_news: List[Dict[str, Any]] = []
    markets: List[Dict[str, Any]] = []
    market_points: List[Dict[str, Any]] = []
    verdict = "UNKNOWN"
    quakes: List[Dict[str, Any]] = []
    eonet_pts: List[Dict[str, Any]] = []

    with concurrent.futures.ThreadPoolExecutor(max_workers=5) as pool:
        rss_futs = [pool.submit(_fetch_rss_task, spec) for spec in _NEWS_FEEDS]
        gdelt_fut = pool.submit(_fetch_gdelt_hotspots, 10)
        mkt_fut = pool.submit(_fetch_yahoo_markets, geo)
        eq_fut = pool.submit(_fetch_usgs_earthquakes)
        eo_fut = pool.submit(_fetch_eonet_events)
        for fut in rss_futs:
            try:
                raw_news.extend(fut.result(timeout=9))
            except Exception:
                pass
        try:
            raw_news.extend(gdelt_fut.result(timeout=7))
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
        "collector_mode": _collector_mode_label(),
        "month_day": now_cn.strftime("%m-%d"),
        "rotation_date": now_cn.strftime("%Y-%m-%d"),
        "updated_at": now_iso,
        "updated_at_cst": now_cn.strftime("%Y-%m-%d %H:%M:%S CST"),
        "live_timestamp_label": format_cst_live_label(now_cn),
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
    wp_path = _wp_cache_path()
    if has_live_data:
        _write_cache_atomic(wp_path, payload)
    with _WP_LOCK:
        _WP_MEM["ts"] = time.monotonic()
        _WP_MEM["mtime"] = _file_mtime(wp_path)
        _WP_MEM["month_day"] = payload["month_day"]
        _WP_MEM["payload"] = payload
    return payload


_REGION_ROTATION_GROUPS = ("southeast_asia", "japan_korea", "world_folklore", "uap_declassified")


def rotate_dossiers_for_date(dossiers: List[Dict[str, Any]], date_seed: str) -> List[Dict[str, Any]]:
    """Deterministically rotate curated mystery dossiers by CST YYYY-MM-DD with regional diversity."""
    if len(dossiers) <= 1:
        return list(dossiers)
    buckets: Dict[str, List[Dict[str, Any]]] = {rg: [] for rg in _REGION_ROTATION_GROUPS}
    others: List[Dict[str, Any]] = []
    for item in dossiers:
        rg = str(item.get("region_group") or "")
        if rg in buckets:
            buckets[rg].append(item)
        else:
            others.append(item)
    for rg, items in buckets.items():
        items.sort(
            key=lambda d: hashlib.sha256(f"{date_seed}:{rg}:{d.get('id', '')}".encode("utf-8")).hexdigest()
        )
    others.sort(
        key=lambda d: hashlib.sha256(f"{date_seed}:other:{d.get('id', '')}".encode("utf-8")).hexdigest()
    )
    ordered_groups = sorted(
        _REGION_ROTATION_GROUPS,
        key=lambda rg: hashlib.sha256(f"group-order:{date_seed}:{rg}".encode("utf-8")).hexdigest(),
    )
    rotated: List[Dict[str, Any]] = []
    max_len = max((len(v) for v in buckets.values()), default=0)
    for idx in range(max_len):
        for rg in ordered_groups:
            if idx < len(buckets[rg]):
                rotated.append(buckets[rg][idx])
    rotated.extend(others)
    return rotated


def interleave_mystery_first_screen(
    rotated_dossiers: List[Dict[str, Any]],
    live_items: List[Dict[str, Any]],
) -> List[Dict[str, Any]]:
    """Weave fresh <=48h live sightings (NEW / 今日新采) into top slots (#2, #4, #6...) among rotated dossiers."""
    fresh_live = [it for it in live_items if it.get("is_new")]
    older_live = [it for it in live_items if not it.get("is_new")]
    if not fresh_live:
        return list(rotated_dossiers) + list(live_items)
    merged: List[Dict[str, Any]] = []
    d_idx = 0
    f_idx = 0
    while d_idx < len(rotated_dossiers) and f_idx < min(len(fresh_live), 6):
        merged.append(rotated_dossiers[d_idx])
        d_idx += 1
        merged.append(fresh_live[f_idx])
        f_idx += 1
    merged.extend(rotated_dossiers[d_idx:])
    merged.extend(fresh_live[f_idx:])
    merged.extend(older_live)
    return merged


def collect_mystery_atlas(rotation_date: Optional[str] = None) -> Dict[str, Any]:
    geo = load_geography_base()
    gaz = geo.get("gazetteer") or []
    base_doc = load_mystery_dossiers()
    dossiers = list(base_doc.get("dossiers") or [])
    ley_lines = list(base_doc.get("ley_lines") or [])
    now_utc = _now_utc()
    now_cn = now_utc.astimezone(CST_TZ)
    now_ms = int(now_utc.timestamp() * 1000)
    cutoff_48h = now_ms - 48 * 3600 * 1000
    date_seed = (rotation_date or now_cn.strftime("%Y-%m-%d")).strip()
    now_iso = now_utc.strftime("%Y-%m-%dT%H:%M:%SZ")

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
        pub_ms = int(it.get("pub_ms") or 0)
        is_fresh_48h = bool(pub_ms > 0 and pub_ms >= cutoff_48h)
        if pub_ms > 0:
            era_cn = dt.datetime.fromtimestamp(pub_ms / 1000.0, tz=CST_TZ).strftime("%m-%d %H:%M")
            era_lbl = f"今日新采 · {era_cn}" if is_fresh_48h else f"{era_cn} CST"
        else:
            era_lbl = it["pub_raw"] or now_cn.strftime("%Y-%m-%d")
        live_items.append({
            "id": f"live-m-{hashlib.sha1((it['source'] + it['raw_title']).encode('utf-8')).hexdigest()[:10]}",
            "region_group": rgroup,
            "beacon_kind": bkind,
            "is_live": True,
            "is_new": is_fresh_48h,
            "badge_label": "NEW · 今日新采" if is_fresh_48h else "LIVE",
            "published_ms": pub_ms,
            "source": it["source"],
            "country_flag": flag,
            "location": loc_lbl,
            "era": era_lbl,
            "threat_tier": "NEW · 今日新采" if is_fresh_48h else ("实时目击/快讯" if is_ufo else "灵异动态快讯"),
            "rating": 4 if is_fresh_48h else 3,
            "title": title[:54],
            "taboo": "",
            "lat": lat,
            "lon": lon,
            "story": story,
            "metric": f"NEW · {it['source']}" if is_fresh_48h else it["source"],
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
    dossiers = rotate_dossiers_for_date(enriched_dossiers, date_seed)
    live_items.sort(key=lambda x: (0 if x.get("is_new") else 1, -int(x.get("published_ms") or 0)))
    new_48h_count = sum(1 for x in live_items if x.get("is_new"))
    first_screen = interleave_mystery_first_screen(dossiers, live_items)[:12]

    counts = {
        "southeast_asia": 0,
        "japan_korea": 0,
        "world_folklore": 0,
        "uap_declassified": 0,
        "live_items": len(live_items),
        "new_48h": new_48h_count,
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
        "collector_mode": _collector_mode_label(),
        "month_day": now_cn.strftime("%m-%d"),
        "rotation_date": date_seed,
        "daily_seed": date_seed,
        "updated_at": now_iso,
        "updated_at_cst": now_cn.strftime("%Y-%m-%d %H:%M:%S CST"),
        "live_timestamp_label": format_cst_live_label(now_cn),
        "counts": counts,
        "live_counts": {
            "total_live": len(live_items),
            "new_48h": new_48h_count,
            "fireballs": len(fireballs[:6]),
            "translated_en": translated_en,
            "rss_zh": zh_count,
            "rss_en": en_count,
        },
        "space_weather": space_weather,
        "total_dossiers": len(dossiers),
        "ley_lines": ley_lines,
        "featured_first_screen": [
            {
                "id": it.get("id"),
                "title": it.get("title"),
                "is_live": bool(it.get("is_live")),
                "is_new": bool(it.get("is_new")),
                "badge_label": it.get("badge_label", ""),
                "location": it.get("location"),
            }
            for it in first_screen
        ],
        "dossiers": dossiers,
        "live_items": live_items,
    }
    ma_path = _ma_cache_path()
    if not live_stale:
        _write_cache_atomic(ma_path, payload)
    with _MA_LOCK:
        _MA_MEM["ts"] = time.monotonic()
        _MA_MEM["mtime"] = _file_mtime(ma_path)
        _MA_MEM["rotation_date"] = date_seed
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
_HISTORY_MEM: Dict[str, Any] = {}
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
    "wf-cn-sanxingdui": "Sanxingdui",
    "wf-cn-mogao-library-cave": "Mogao Caves",
    "wf-cn-forbidden-city-zhenfei": "Forbidden City",
    "wf-cn-tianchi-monster": "Heaven Lake",
    "wf-cn-lop-nur-mystery": "Lop Nur",
    "wf-cn-shennongjia-hominid": "Shennongjia",
    "wf-cn-longyou-caves": "Longyou Caves",
    "wf-cn-huashan-grottoes": "Tunxi District",
    "sea-my-kellies-castle": "Kellie's Castle",
    "sea-sg-bukit-timah-truss": "Bukit Timah",
    "sea-id-mount-merapi-kraton": "Mount Merapi",
    "sea-vn-hue-imperial-citadel": "Imperial City of Huế",
    "sea-kh-angkor-ta-prohm": "Ta Prohm",
    "jp-kyoto-kifune-ushi": "Kifune Shrine",
    "jp-yonaguni-monument": "Yonaguni Monument",
    "jp-unzen-old-hotel": "Mount Unzen",
    "kr-gyeongju-cheomseongdae": "Cheomseongdae",
    "kr-yeongdeok-hill-house": "Yeongdeok County",
    "wf-bo-tiwanaku-puma-punku": "Pumapunku",
    "wf-na-skeleton-coast": "Skeleton Coast",
    "wf-uk-flannan-isles-lighthouse": "Flannan Isles Lighthouse",
    "wf-mx-chichen-itza-kukulkan": "El Castillo, Chichen Itza",
    "wf-ve-catatumbo-lightning": "Catatumbo lightning",
    "uap-shag-harbour-1967": "Shag Harbour UFO incident",
    "uap-jal-1628-alaska": "Japan Air Lines Cargo Flight 1628 incident",
}

_FOLKLORE_EXPANSION_DOSSIERS: List[Dict[str, Any]] = [
    {
        "id": "wf-cn-sanxingdui",
        "region_group": "world_folklore",
        "beacon_kind": "ghost",
        "country_flag": "🇨🇳",
        "location": "中国 · 四川广汉三星堆遗址",
        "era": "公元前1600—前1100年",
        "threat_tier": "上古青铜谜团",
        "rating": 5,
        "title": "三星堆祭祀坑：纵目青铜神面与通天神树之谜",
        "taboo": "展馆内严禁使用闪光灯直射金杖与象牙微雕；民间敬畏古蜀祭祀器物，忌戏谑摹仿神巫手势。",
        "lat": 30.9931,
        "lon": 104.1986,
        "story": "沉睡在成都平原鸭子河南岸的三星堆古城，自 1986 年与 2021 年先后揭开八座大型器物祭祀坑以来，彻底改写了世人对上古东亚文明的想象。坑内集中出土了高达 3.96 米的青铜神树、眼球柱状外凸达 16 厘米的青铜纵目面具、黄金权杖以及数以百计被集中焚烧砸毁后郑重掩埋的青铜神像与象牙。\n\n最令考古界困惑的是，如此璀璨庞大的神权古国为何在商末周初突然将全部宗庙重器毁坏深埋，且在中原浩如烟海的传世甲骨与竹书中几乎未留下一字半句的直接记载。直到西晋《华阳国志》才隐约提及古蜀王蚕丛“其目纵，始称王”，与地下沉睡三千年的青铜巨面惊人吻合，却无从解释其冶金配方与矿料万里迁徙路径。\n\n如今三星堆新一轮碳十四测年与跨学科金相研究仍在持续推进，关于古蜀先民迁徙往金沙遗址的灾变诱因——究竟是特大洪水、地震改道还是神权更迭——依旧是东方考古史上最具奇幻色彩的未解卷宗。",
        "is_live": False,
        "source": "Global Folklore Atlas",
        "metric": "上古青铜谜团"
    },
    {
        "id": "wf-cn-mogao-library-cave",
        "region_group": "world_folklore",
        "beacon_kind": "ghost",
        "country_flag": "🇨🇳",
        "location": "中国 · 甘肃敦煌莫高窟第17窟",
        "era": "11世纪初封存 / 1900年重现",
        "threat_tier": "丝路千年秘窟",
        "rating": 5,
        "title": "敦煌藏经洞封门迷雾：五万卷古籍一夜隐匿之谜",
        "taboo": "石窟壁画极度脆弱，严禁触摸彩塑或带入强光水汽；鸣沙山夜风轰鸣时忌单独偏离栈道。",
        "lat": 40.0359,
        "lon": 94.8042,
        "story": "公元 1900 年盛夏，莫高窟道士王圆箓在清理第 16 窟甬道积沙时，敲击北壁听见空洞回响，揭开泥皮绘壁后竟发现一间仅数平方米的暗室（今第 17 窟），洞内从地面直顶窟顶密密麻麻塞满了自晋唐至北宋初年的佛经、道卷、摩尼教残页、吐蕃文书、星图与丝绸幡画逾五万件。\n\n这批跨越七个世纪、涵盖十余种失传古文字的无价文献，究竟在公元 1035 年前后因何缘故被僧众仓促封入暗壁并绘上壁画彻底隐去踪迹？百年来学界先后提出“躲避西夏兵燹说”“喀喇汗王朝东进避难说”与“废弃经卷集中供养瘗埋说”，却始终没有任何一纸题记写明封门当夜的真实变故。\n\n更富传奇色彩的是，为何此后西夏、蒙元近九百年间莫高窟香火不断，竟无一人察觉甬道一墙之隔藏着整座中古欧亚文明的记忆宝库。藏经洞的封闭真因至今位列丝绸之路头号历史悬案。",
        "is_live": False,
        "source": "Global Folklore Atlas",
        "metric": "丝路千年秘窟"
    },
    {
        "id": "wf-cn-forbidden-city-zhenfei",
        "region_group": "world_folklore",
        "beacon_kind": "ghost",
        "country_flag": "🇨🇳",
        "location": "中国 · 北京故宫东路宁寿宫北侧",
        "era": "明永乐至今 · 六百年深宫",
        "threat_tier": "A级宫闱奇谈",
        "rating": 4,
        "title": "紫禁城红墙雷雨夜影与宁寿宫古井轶闻",
        "taboo": "闭馆清场后严禁滞留未开放院落；古建筑群忌跨越警戒绳或向枯井投掷硬币杂物。",
        "lat": 39.9197,
        "lon": 116.4008,
        "story": "拥有九千余间殿宇楼阁的北京故宫，自明永乐十八年建成以来历经两朝二十四帝与无数宫廷剧变。每逢盛夏闷雷骤雨之夜，东西六宫夹道与贞顺门珍妃井周边便在老北京民间流传着宫灯晃影、丝竹隐约与夜巡脚步的奇异传闻，其中尤以 1992 年雷雨天游客目击红墙掠影的故事流传最广。\n\n古建与物理学者曾对红墙显影假说做过矿物分析：故宫宫墙涂刷的朱砂红土富含四氧化三铁等磁性氧化物，民间遂衍生出“强雷电磁场耦合潮湿墙体记录瞬时光影”的都市传说；而声学研究人员则发现，狭长高耸的宫墙夹道在狂风掠过琉璃瓦脊与排水兽口时，极易产生类似人声呜咽与木履敲击的亥姆霍兹共振。\n\n尽管科学界早已澄清所谓“天然录像”并无实证，但深宫重门在暮色与飞雪中的肃穆气场，连同珍妃井口仅十寸宽的铁栓石栏，依然令这里成为华语世界最富历史沧桑感的宫闱怪谈地标。",
        "is_live": False,
        "source": "Global Folklore Atlas",
        "metric": "A级宫闱奇谈"
    },
    {
        "id": "wf-cn-tianchi-monster",
        "region_group": "world_folklore",
        "beacon_kind": "ufo",
        "country_flag": "🇨🇳",
        "location": "中国 · 吉林长白山火山口天池",
        "era": "1903年地方志至当代目击",
        "threat_tier": "火山深水异兽",
        "rating": 4,
        "title": "长白山天池水怪档案：海拔两千米火山湖的黑影破浪",
        "taboo": "天池气象瞬息万变、湖水凛冽刺骨，严禁翻越火山口护栏或操控未报备无人机低空掠水。",
        "lat": 42.0062,
        "lon": 128.0572,
        "story": "镶嵌在海拔 2189 米火山锥顶的长白山天池，最深处达 373 米，一年中有大半年冰封雪裹、水温极低、水生食物链极为贫瘠。然而自清光绪二十九年（1903 年）《长白山江冈志略》记载猎人目击“金黄色巨兽自水心昂首出水”以来，百余年间已有数十批气象员、边防人员与摄影师拍到不明生物在镜面湖心犁出长长人字形白浪。\n\n1980 年 8 月与 2005 年、2013 年夏季的多起集体目击尤为轰动：多名在天文峰顶观测的人员通过高倍望远镜看到体大如牛、头部乌黑发光的游动目标逆风疾行，速度远超水禽，旋即潜入深渊消失无踪，岸边却从未打捞到大型未知水生脊椎动物遗骸。\n\n生态学家曾提出棕熊或东北虎横渡火山口湖、大群冷水虹鳟聚群翻花、水下温泉气泡翻涌乃至火山湖特殊光学海市蜃楼等解释，但至今没有任何一种假说能完全覆盖全部近距影像，令这座中朝界湖始终笼罩着神秘面纱。",
        "is_live": False,
        "source": "Global Folklore Atlas",
        "metric": "火山深水异兽"
    },
    {
        "id": "wf-cn-lop-nur-mystery",
        "region_group": "world_folklore",
        "beacon_kind": "ufo",
        "country_flag": "🇨🇳",
        "location": "中国 · 新疆若羌罗布泊雅丹无人区",
        "era": "1980年科考失踪悬案",
        "threat_tier": "S级生命禁区",
        "rating": 5,
        "title": "罗布泊干涸耳廓与库木塔格迷雾：无人区科考失踪悬案",
        "taboo": "罗布泊腹地系国家级自然保护与高危无人区，严禁任何未经法定审批的私自穿越探险！",
        "lat": 40.1667,
        "lon": 90.5833,
        "story": "在卫星俯瞰图上宛如一只巨大人类耳廓的罗布泊，曾是孕育楼兰古国与小河墓地船棺文明的西域大泽，干涸后化作遍布坚硬盐壳与迷宫般风蚀雅丹的死亡瀚海。1980 年 6 月 17 日，著名科学家彭加木率队考察至库木塔格沙漠东缘苦井沟一带，在留下“我往东去找水井”的铅笔字条后孤身走入烈日沙暴，军民出动直升机与数百人拉网搜寻数次竟未能寻获遗踪。\n\n由于搜救范围极广却毫无线索，互联网时代围绕罗布泊衍生出“双鱼玉佩镜像”等充满科幻色彩的都市怪谈；而在真实地理考察记录中，罗布泊夏季地表温度可逾 70℃、流沙移动剧烈，强磁异常带与冷暖气流折射产生的多重海市蜃楼足以令经验最丰富的向导瞬间迷失方位。\n\n小河墓地出土的微笑干尸与千年麻黄枝巫术遗存，更添上古西域荒原的苍凉诡谲。这片“死亡之海”至今仍是探险史与民俗奇谈交织的禁忌坐标。",
        "is_live": False,
        "source": "Global Folklore Atlas",
        "metric": "S级生命禁区"
    },
    {
        "id": "wf-cn-shennongjia-hominid",
        "region_group": "world_folklore",
        "beacon_kind": "ghost",
        "country_flag": "🇨🇳",
        "location": "中国 · 湖北神农架原始林区板壁岩",
        "era": "1974—1981 大规模科考至今",
        "threat_tier": "原始林海迷踪",
        "rating": 4,
        "title": "神农架板壁岩“野人”毛发与竹林大脚印科考卷宗",
        "taboo": "高山箭竹林常年云雾锁谷且多毒蛇黑熊，严禁离开生态步道深入无人核心保护区。",
        "lat": 31.4647,
        "lon": 110.3056,
        "story": "绵延鄂西群山之巅的神农架保留着北纬 31° 罕见的第四纪冰川孑遗原始冷杉与箭竹林海，白化动物（白熊、白麂、白蛇）频频现身。自《山海经》与明清方志记载“毛人”以来，1976 年 5 月六名林区干部在夜间行车途中近距照见一尊通体棕红长毛、直立行走且无尾的高大奇异生物，直接触发了中科院组织的历时数年大规模鄂西北奇异动物科学考察。\n\n考察队在海拔 2600 米的板壁岩高山草甸与烂泥洼一带先后浇铸到长达 42 厘米、步幅逾两米的类人赤足石膏脚印模型，采集到数千根髓质结构异于已知熊猴的红棕色毛发，并发现用竹枝扭编成的简陋窝巢，但始终未能捕获活体或完整骨骼标本。\n\n古人类学者曾探讨巨猿残存后裔的微弱可能，动物学家则倾向于直立觅食的变异棕熊或大型短尾猴误认。无论真相如何，云雾缭绕的板壁岩奇石阵至今留存着半个世纪的未解科考传奇。",
        "is_live": False,
        "source": "Global Folklore Atlas",
        "metric": "原始林海迷踪"
    },
    {
        "id": "wf-cn-longyou-caves",
        "region_group": "world_folklore",
        "beacon_kind": "ufo",
        "country_flag": "🇨🇳",
        "location": "中国 · 浙江衢州龙游凤凰山石窟",
        "era": "1992年抽水重现 · 年代成谜",
        "threat_tier": "地下几何迷宫",
        "rating": 5,
        "title": "龙游地下巨型石窟群：无一字记载的斜面擎天石室",
        "taboo": "洞内湿度高且保留千年原始岩柱应力平衡，严禁敲击鱼尾形承重石柱或攀爬斜壁。",
        "lat": 29.0619,
        "lon": 119.1817,
        "story": "1992 年 6 月，浙江龙游四位村民用四台抽水机连续十七昼夜抽干村口被称作“无底塘”的深潭，水面退去后竟露出一座由人工一凿一斧掏空的宏伟地下红砂岩大厅。随后在方圆不到一平方公里的凤凰山丘陵地下，接连探明 24 座彼此仅隔数十厘米薄壁却互不凿穿、倾角精准一致的巨型金字塔状斜顶石窟。\n\n整组石窟累计开凿搬运岩石逾百万立方米，洞壁满布整齐划一的平行斜凿纹，石柱截面呈精密力学计算的熨斗形以抵御穹顶塌方；然而令人匪夷所思的是，抽干潭水后洞内既无火把烟熏痕迹、无墓葬骸骨、无摩崖造像，二十四史与历代衢州地方志中更找不到半句营造记录。\n\n学界围绕“越王勾践秘密屯兵库”“汉代采石场改建王陵废址”或“道教洞天秘所”争论三十余年仍无定论，百万方红砂岩的去向至今成谜。",
        "is_live": False,
        "source": "Global Folklore Atlas",
        "metric": "地下几何迷宫"
    },
    {
        "id": "wf-cn-huashan-grottoes",
        "region_group": "world_folklore",
        "beacon_kind": "ghost",
        "country_flag": "🇨🇳",
        "location": "中国 · 安徽黄山屯溪新安江畔花山谜窟",
        "era": "晋唐古凿 · 2000年发现",
        "threat_tier": "新安江底暗宫",
        "rating": 4,
        "title": "徽州花山谜窟：潜伏新安江底的三十六座无名巨洞",
        "taboo": "部分洞厅直接延伸至新安江河床水位线以下，游览须循灯光栈道，勿入未开放支洞。",
        "lat": 29.7347,
        "lon": 118.4142,
        "story": "北纬 30° 线上与龙游石窟遥相呼应的徽州花山谜窟，隐匿于屯溪新安江沿岸青山腹地，目前已探明 36 座大小石窟。其中第 35 号“地下宫殿”总面积逾一万两千平方米，由二十六根周长十余米的巨型异形岩柱撑起高阔穹顶，洞中套洞、水中有潭，甚至部分厅室延伸至新安江河床之下却滴水不漏。\n\n对洞内残存木炭与钟乳石皮壳的测年指向距今约 1500 至 1700 年前的晋唐之际，但在文风鼎盛、族谱碑刻记事巨细靡遗的古徽州，如此浩大费时的人工地下工程竟然同样在史籍中彻底隐形，连清运出的数百万吨石料也不知所踪。\n\n每当人在主厅中央击掌说话，四壁斜面便会叠加出奇特的多重回声与扩音共鸣，关于古人究竟为何在江底开凿这片不见天日的迷宫，至今仍是皖南山水间的一大奇案。",
        "is_live": False,
        "source": "Global Folklore Atlas",
        "metric": "新安江底暗宫"
    },
    {
        "id": "sea-my-kellies-castle",
        "region_group": "southeast_asia",
        "beacon_kind": "ghost",
        "country_flag": "🇲🇾",
        "location": "马来西亚 · 霹雳州华都牙也近打河畔",
        "era": "1915—1926 未竟古堡",
        "threat_tier": "A级南洋古堡",
        "rating": 4,
        "title": "凯利古堡 Kellie's Castle：丛林暗道与回廊踱步的庄园主",
        "taboo": "古堡地下酒窖与逃生暗道湿滑幽暗，日落闭园后忌在二楼摩尔拱廊独自停留呼唤。",
        "lat": 4.475,
        "lon": 101.0878,
        "story": "坐落在霹雳州橡胶林与近打河岸高地上的凯利古堡，由苏格兰橡胶种植园大亨威廉·凯利·史密斯于 1915 年动工兴建，融合了苏格兰堡垒、摩尔式马蹄拱窗与南印度砖石工艺，甚至预留了马来亚第一部电梯井与多条通往河岸印度庙的地下秘道。然而施工期间西班牙流感突袭营地夺走大批工匠性命，1926 年凯利本人也在远赴里斯本采购电梯设备途中突发肺炎暴毙，古堡自此永远停格在未完工状态。\n\n近百年来，周边居民与夜间值守人员屡次传出在二楼悬空拱廊看见身着殖民时期白色亚麻西装的高瘦洋人凭栏远眺，以及孩童房间门口闪过小女孩身影的目击谈；二战日占时期古堡附近曾发生处决惨剧，更令地窖与螺旋暗梯笼罩上一层阴郁气息。\n\n如今马来西亚遗产部门将白昼的凯利古堡修缮为历史文化景区，但那口空悬百年的电梯竖井与不知通向何处的封死暗道，仍是南洋最著名的英殖时代灵异地标。",
        "is_live": False,
        "source": "Global Folklore Atlas",
        "metric": "A级南洋古堡"
    },
    {
        "id": "sea-sg-bukit-timah-truss",
        "region_group": "southeast_asia",
        "beacon_kind": "ghost",
        "country_flag": "🇸🇬",
        "location": "新加坡 · 武吉知马自然保护区与旧铁道桥",
        "era": "1932年铁桥 · 二战激战地",
        "threat_tier": "热带雨林夜忌",
        "rating": 4,
        "title": "武吉知马旧铁道黑桥：夜雾雨林中的末班蒸汽幻听",
        "taboo": "夜间穿行铁路绿廊切忌捡拾树根旁供品或回应林间陌生呼名；遇浓雾白花香应安静快步离开。",
        "lat": 1.3408,
        "lon": 103.7819,
        "story": "横跨武吉知马路上空的黑色铸铁桁架铁路桥建于 1932 年，曾是连接新加坡丹戎巴葛与马来半岛老火车干线的咽喉，紧邻的新加坡最高自然制高点武吉知马山更在 1942 年 2 月爆发过二战守岛战役最惨烈的昼夜肉搏战。2011 年末班列车停运后，锈迹斑斑的铁梁与两侧幽深次生雨林化作夜跑者与民俗爱好者的试胆路线。\n\n新加坡民间流传，深夜子时走过黑铁桥中段的人偶尔会听见早已拆除铁轨的方向传来沉重蒸汽机车轰鸣与铁轮摩擦声；而在紧邻山麓的老橡胶林径，马来民俗中的白衣红花香女灵 Pontianak 与二战行军残影更是狮城德士司机耳熟能详的夜谈题材。\n\n白天的铁道走廊如今已是绿意盎然的市民生态步道，唯独入夜零星路灯照不到的桥腹阴影下，潮湿热带季风穿过钢梁缝隙的低沉哨音依旧令人背脊发凉。",
        "is_live": False,
        "source": "Global Folklore Atlas",
        "metric": "热带雨林夜忌"
    },
    {
        "id": "sea-id-mount-merapi-kraton",
        "region_group": "southeast_asia",
        "beacon_kind": "ghost",
        "country_flag": "🇮🇩",
        "location": "印尼 · 中爪哇日惹默拉皮活火山",
        "era": "马打兰王朝至今 · 神圣轴线",
        "threat_tier": "火山灵界王廷",
        "rating": 5,
        "title": "默拉皮火山无形王廷：爪哇神圣轴线北端的守山祭司",
        "taboo": "登山严禁穿戴南洋海神禁忌的刺眼青绿色衣物，更不可在熔岩残迹村落大声喧哗或带走火山石。",
        "lat": -7.5407,
        "lon": 110.4457,
        "story": "终年冒着硫磺白烟的默拉皮火山（意为“火焰之山”）是印尼最活跃、最危险的层状活火山，在爪哇传统宇宙观中，它与日惹苏丹王宫及印度洋南海女王神殿共同串起一条南北笔直贯通的“神圣灵界中轴线”。当地人深信火山口内部平行存在着一座肉眼不可见的庞大无形王廷（Kraton Merapi），由山灵统率无形兵马护佑或惩戒人间。\n\n数百年来，日惹王室世代委任“火山守门人（Juru Kunci）”专职倾听山体低频脉动与梦境征兆，每年定期攀上火山腹地举行隆重的 Labuhan 献祭礼。2010 年大喷发前夕，年逾八旬的传奇守门人马里占爷爷坚持留在基纳赫焦村旧居履行祭司职责直至在火山碎屑流中殉职、遗体保持虔诚跪拜姿态的往事，震撼了整个东南亚。\n\n如今被火山灰吞没的旧村已辟为纪念遗址，浓雾笼罩的焦黑熔岩沟壑间，甘美兰铜锣幻听与守山火光传说依旧世代相传。",
        "is_live": False,
        "source": "Global Folklore Atlas",
        "metric": "火山灵界王廷"
    },
    {
        "id": "sea-vn-hue-imperial-citadel",
        "region_group": "southeast_asia",
        "beacon_kind": "ghost",
        "country_flag": "🇻🇳",
        "location": "越南 · 承天顺化阮朝紫禁城",
        "era": "1804—1945 皇城 · 1968战火",
        "threat_tier": "A级古都夜禁",
        "rating": 4,
        "title": "顺化大内紫禁城：香江夜雾中的残殿雅乐与午门回声",
        "taboo": "古皇城废墟草丛多砖井残垣，夜间切忌擅闯未照明断壁或对着神龛牌位拍照戏谑。",
        "lat": 16.4698,
        "lon": 107.5784,
        "story": "依傍香江北岸建造的顺化皇城，是越南阮朝十三代帝王的都城，规制仿照北京紫禁城设护城河、午门、太和殿与后宫院落。在长达百余年的王朝兴衰、法国殖民炮火以及 1968 年新春战役长达二十六天的逐屋巷战中，大内紫禁城过半木构宫殿化为焦土，护城河与荒草庭院掩埋了无数宫人、禁军与平民的往事。\n\n顺化老城居民世代流传，每逢农历七月细雨绵绵的夜晚，空无一人的阅是堂古戏台与延寿宫断垣方向会飘出幽微的宫廷雅乐（Nhã nhạc）琵琶拍板声；而在午门城楼与显仁门一带执勤的夜班守卫，也常提及听见整齐划一的旧式步履掠过青石板路，举灯照射却只有斑驳树影与青苔城砖。\n\n历经数十年联合国教科文组织修复工程，白天的顺化皇城重现金色琉璃风华，但大片仍留存弹孔与焦痕的残垣荒园，入夜后依然弥漫着深沉的王朝旧梦气息。",
        "is_live": False,
        "source": "Global Folklore Atlas",
        "metric": "A级古都夜禁"
    },
    {
        "id": "sea-kh-angkor-ta-prohm",
        "region_group": "southeast_asia",
        "beacon_kind": "ghost",
        "country_flag": "🇰🇭",
        "location": "柬埔寨 · 暹粒吴哥古迹塔普伦寺",
        "era": "1186年建寺 · 巨树吞城",
        "threat_tier": "巨树神庙秘境",
        "rating": 4,
        "title": "吴哥塔普伦寺：木棉巨根缠绕的回音冥想室与丛林神灵",
        "taboo": "严禁在回音石室以外敲打砂岩浮雕，日落清场后切勿滞留雨林石廊以免惊扰护寺 Neak Ta。",
        "lat": 13.4348,
        "lon": 103.8891,
        "story": "由高棉国王阇耶跋摩七世于 1186 年为纪念母亲而兴建的塔普伦寺，在吴哥王朝迁都废弃后被热带雨林吞噬了近五个世纪。粗壮如巨蟒的吉贝木棉与绞杀榕气根顺着砂岩塔顶盘错垂落，将整座神庙死死箍在树根与巨石的角力平衡之中，一旦砍树庙宇便会瞬间坍塌。\n\n寺内中央藏有一间令声学专家啧啧称奇的“敲胸回音塔室”：游客站在特定石砖上拍击自己胸膛，整座石塔会发出低沉如洪钟战鼓般的轰鸣共振，而在同一室内拍手、跺脚或呼喊却完全激不起同样回响。当地高棉守林人相信每株百年巨榕都栖息着护法神灵（Neak Ta），夜幕降临时长廊深处常有白雾凝聚成仙女阿普莎拉舞姿。\n\n在晨曦薄雾与暮色鸦啼交替之际，塔普伦寺石缝间窥伺的微笑佛面与虬结树影，完美诠释了东南亚古文明遗迹摄人心魄的神秘美学。",
        "is_live": False,
        "source": "Global Folklore Atlas",
        "metric": "巨树神庙秘境"
    },
    {
        "id": "jp-kyoto-kifune-ushi",
        "region_group": "japan_korea",
        "beacon_kind": "ghost",
        "country_flag": "🇯🇵",
        "location": "日本 · 京都左京区鞍马山麓贵船神社奥宫",
        "era": "平安时代至今 · 丑时参拜源流",
        "threat_tier": "A级古典咒传",
        "rating": 5,
        "title": "京都贵船神社奥宫：千年杉林深处的“丑时参拜”发源地",
        "taboo": "严禁在神木上钉任何器物（毁损古杉属违法重罪）；深夜勿擅入奥宫暗林惊扰山间祭场。",
        "lat": 35.1264,
        "lon": 135.7629,
        "story": "沿京都鸭川源头溯溪深入鞍马山谷，两侧朱红献灯夹道的贵船神社是供奉水神高龗神的千年古社，而再往上游幽暗杉木林步行数百米的“奥宫”，不仅地下封印着传说严禁窥视的“船形石”，更是日本古典怪谈与能剧《铁轮》中“丑时参拜（丑の刻参り）”传说的正统发源地。\n\n据平安时代《平家物语·剑卷》记载，宇治桥姬因嫉恨负心人，在贵船神明指点下头戴插满三支燃烛的铁三脚架、身披白衣、面涂朱丹，于万籁俱寂的丑时（凌晨一时至三时）潜入深林将五寸铁钉锤入神杉，且往返途中绝不能被任何活人撞见，否则咒力反噬。江户至近代果真多次在奥宫古杉树皮上发现陈年铁钉孔痕。\n\n白昼的贵船溪谷清泉潺潺、水占卜签诗风雅迷人，但一过黄昏山雾漫过参道巨杉，奥宫深处隔绝尘世的凛冽灵气仍让无数民俗学者心生敬畏。",
        "is_live": False,
        "source": "Global Folklore Atlas",
        "metric": "A级古典咒传"
    },
    {
        "id": "jp-yonaguni-monument",
        "region_group": "japan_korea",
        "beacon_kind": "ufo",
        "country_flag": "🇯🇵",
        "location": "日本 · 冲绳与那国岛南岸海底遗迹",
        "era": "1986年潜水发现 · 万年前海侵",
        "threat_tier": "深海巨石迷城",
        "rating": 5,
        "title": "与那国岛海底阶梯巨石：沉没太平洋黑潮下的几何祭坛",
        "taboo": "该海域正处黑潮强流交汇带、暗流汹涌，非持有高阶流潜资质并随当地向导严禁下潜！",
        "lat": 24.4328,
        "lon": 123.0114,
        "story": "1986 年冬季，潜水教练新嵩喜八郎在琉球群岛最西端的与那国岛南侧新川鼻海域寻找双髻鲨观察点时，意外在水下 5 至 25 米的蔚蓝深海中撞见一座长达 150 米、宽约 40 米、高近 27 米的庞大阶梯状砂岩平台。岩体表面遍布近乎垂直切割的 90 度直角露台、笔直排水沟槽、对称双巨石门以及貌似巨龟与人面轮廓的石雕结构。\n\n琉球大学海洋地质学者木村政昭团队历经十余年测绘认为，这些规则的直角台阶、护墙与柱洞极可能是距今一万年前末次冰期海平面尚未抬升时由史前人类加工修筑的陆上祭祀城址；而另一派构造地质学家则主张砂岩层理在太平洋板块强震与黑潮急流长期冲刷下亦能剥离出平直阶梯。\n\n无论系失落古陆遗构还是大自然鬼斧神工，当潜水员顺着黑潮掠过幽蓝水底的直角石阶时，那种仿佛闯入远古神殿废墟的压迫感堪称东亚海域一绝。",
        "is_live": False,
        "source": "Global Folklore Atlas",
        "metric": "深海巨石迷城"
    },
    {
        "id": "jp-unzen-old-hotel",
        "region_group": "japan_korea",
        "beacon_kind": "ghost",
        "country_flag": "🇯🇵",
        "location": "日本 · 长崎岛原半岛云仙地狱温泉乡",
        "era": "江户殉教史 · 1991火山碎屑流",
        "threat_tier": "硫磺雾谷奇谈",
        "rating": 4,
        "title": "云仙地狱硫磺白雾：沸腾喷气孔与雾夜温泉古道回响",
        "taboo": "地狱谷地壳薄脆、喷气温度逾百摄氏度且含高浓度硫化氢，严禁跨越木栈道踏入灰白泥沼。",
        "lat": 32.7397,
        "lon": 130.2628,
        "story": "位于长崎岛原半岛中央的云仙岳，脚下遍布三十余处终日嘶鸣喷涌乳白蒸汽的强酸性硫磺泥泉，空气中弥漫着浓烈刺鼻的硫磺味，自古便被称为“云仙地狱”。17 世纪江户幕府禁教时期，此处沸腾的滚泉曾发生过多起令人战栗的潜伏教徒受刑惨剧，清叫地狱、阿鼻地狱等名称沿用至今。\n\n1991 年云仙普贤岳更爆发致命火山碎屑流，吞没山麓房舍与驻守记者。当地老温泉旅馆与夜班巴士司机间一直流传着：每逢浓雾锁山、能见度不足五米的深夜，白烟翻滚的地狱栈道深处偶尔会映出提着旧式灯笼缓步穿行的队列轮廓，走近时却只有滚烫泉眼咕嘟翻泡的声响。\n\n如今云仙温泉乡是九州知名的避暑胜地，但立于寸草不生的苍白硫磺岩坡间仰望活火山穹顶，生死交界般的荒凉气场依然扑面而来。",
        "is_live": False,
        "source": "Global Folklore Atlas",
        "metric": "硫磺雾谷奇谈"
    },
    {
        "id": "kr-gyeongju-cheomseongdae",
        "region_group": "japan_korea",
        "beacon_kind": "ufo",
        "country_flag": "🇰🇷",
        "location": "韩国 · 庆尚北道庆州月城瞻星台与鸡林",
        "era": "公元7世纪新罗善德女王时期",
        "threat_tier": "千年星象秘石",
        "rating": 4,
        "title": "庆州瞻星台与鸡林夜光：新罗古坟群上空的千年天象异录",
        "taboo": "大陵苑王陵草坡与千年石台严禁攀爬踩踏；夜间穿行鸡林古木群请保持肃静。",
        "lat": 35.8347,
        "lon": 129.219,
        "story": "矗立在千年古都庆州王陵平原中央的瞻星台，建于新罗善德女王在位期间（7 世纪），由 362 块精密打磨的花岗岩石块垒砌成高 9.17 米的优雅曲颈瓶状石塔，精准暗合阴历一年日数、二十四节气与二十八星宿。紧邻石台南侧的“鸡林”幽暗古槐林，则是《三国遗事》记载新罗金氏王族始祖金阏智随紫云白光与金盒自天降临树梢的神话圣林。\n\n令人称奇的是，《三国史记》与《朝鲜王朝实录》跨越多朝详尽收录了庆州与岭南夜空出现的数十起异常天象——包括悬停不动的赤白圆盘如洗脸铜盆、昼现飞行的发光瓮器以及伴随雷鸣坠入鸡林方向的火光，其形态描述竟与现代 UAP 观测档案高度神似。\n\n每当夜幕低垂、连绵起伏的巨型草冢群亮起幽柔地灯，孤立旷野千余年历经强震不倒的瞻星台，仿佛仍在凝视着新罗星官曾仰望的苍穹。",
        "is_live": False,
        "source": "Global Folklore Atlas",
        "metric": "千年星象秘石"
    },
    {
        "id": "kr-yeongdeok-hill-house",
        "region_group": "japan_korea",
        "beacon_kind": "ghost",
        "country_flag": "🇰🇷",
        "location": "韩国 · 庆尚北道盈德郡长沙海滩山坡",
        "era": "1950年登陆战 · 1980年代荒废",
        "threat_tier": "韩国三大凶宅",
        "rating": 4,
        "title": "盈德海岬废弃洋楼：长沙海岸绝壁上的韩国三大心灵禁地",
        "taboo": "海岬老旧建筑结构风化严重且已拆除部分危墙，切勿夜间翻越海岸围挡涉险。",
        "lat": 36.2836,
        "lon": 129.3769,
        "story": "俯瞰东海波涛的庆尚北道盈德郡长沙里海岸山坡上，曾矗立着一栋白色二层西式洋楼，与京畿道昆池岩精神病院、忠清北道堤川花园餐厅并称韩国现代民俗公认的“三大凶宅”。该地紧邻 1950 年 9 月长沙里登陆战滩头——当年七百余名平均年龄仅十七岁的学徒兵在此冒死抢滩牵制敌军，伤亡惨重。\n\n洋楼于 1980 年代建成经营海景餐厅后不久，历任店主与租户便接连遭遇怪病或生意破败而仓促弃屋远走。此后三十余年间，韩国各大电视台《深夜怪谈会》与灵异探险摄制组多次赴现场实测，频繁录到无风紧闭门扇撞击、地下室莫名冷流与酷似军靴踏过碎石的声响。\n\n尽管当地政府近年结合长沙登陆战纪念公园整治拆除了濒临坍塌的旧屋残体，但每逢秋季海雾漫上绝壁松林，关于学徒兵归乡残影的传说仍在东海岸流传。",
        "is_live": False,
        "source": "Global Folklore Atlas",
        "metric": "韩国三大凶宅"
    },
    {
        "id": "wf-bo-tiwanaku-puma-punku",
        "region_group": "world_folklore",
        "beacon_kind": "ufo",
        "country_flag": "🇧🇴",
        "location": "玻利维亚 · 拉巴斯高原普玛彭古巨石遗址",
        "era": "公元500—950年 · 海拔3850米",
        "threat_tier": "高原巨石拼图",
        "rating": 5,
        "title": "普玛彭古 Puma Punku：安第斯高原本无轮铁时代的精密H形模组巨石",
        "taboo": "海拔近四千米极易高原反应，严禁踩踏散落的H形安山岩精雕构件或刮擦凹槽铜扣痕。",
        "lat": -16.5617,
        "lon": -68.6799,
        "story": "坐落在的喀喀湖南岸海拔 3850 米荒凉高原上的普玛彭古（意为“美洲狮之门”），是前印加蒂亚瓦纳科文明留下的最不可思议建筑废墟。荒原上散落着单块重达 130 余吨的红砂岩基座与坚硬无比的灰色安山岩预制构件——其中最著名的成排“H形石块”尺寸如同现代数控机床批量浇铸，转角内凹呈锐利直角，接缝连剃须刀片都难以插入。\n\n在没有铁器、没有轮车也没有已知书写图纸的年代，高原工匠不仅将百吨巨石自十余公里至九十公里外的采石场跨湖翻山运抵此地，还在石块交接槽内现场熔铸“铜砷镍三元青铜工字扣”实现抗震锁合。后世印加人初见这片早已崩塌千年的废墟时大为震撼，在神话中称其为创世神维拉科查一夜之间用神力筑就的圣殿。\n\n究竟是何种超级古震或湖啸将整座神庙如同积木般震碎抛散，至今仍是南美考古与古工程学界争论不休的传奇现场。",
        "is_live": False,
        "source": "Global Folklore Atlas",
        "metric": "高原巨石拼图"
    },
    {
        "id": "wf-na-skeleton-coast",
        "region_group": "world_folklore",
        "beacon_kind": "ghost",
        "country_flag": "🇳🇦",
        "location": "纳米比亚 · 大西洋骷髅海岸沙漠带",
        "era": "15世纪航海时代至今",
        "threat_tier": "S级航海坟场",
        "rating": 5,
        "title": "纳米比亚骷髅海岸：深入大漠腹地的幽灵沉船与地狱之门海雾",
        "taboo": "海滩与纳米布沙漠交界终年冷雾弥漫、方圆百里滴水全无，无卫星定位与四驱车队绝不可孤身入内。",
        "lat": -20.1167,
        "lon": 13.0667,
        "story": "绵延纳米比亚北部五百公里的大西洋岸线，被古老桑族布须曼人敬畏地称为“神明盛怒时造就的土地”，葡萄牙航海家则径直称之为“地狱之门”。冰冷的本格拉寒流与炽热的纳米布沙漠热风在此日夜碰撞，催生出一年超过两百天笼罩海面的浓密死雾、暗礁与狂暴离岸浪，数百年间吞噬了上千艘帆船、邮轮与潜艇。\n\n最诡异的景象莫过于行走在远离海浪数百米乃至数公里的金色沙丘腹地时，浓雾中会冷不防浮现出一艘完整倾斜的巨大钢铁轮船残骸（如 1909 年触礁后因海岸沙洲持续向大洋推进而被“困在沙漠中央”的爱德华·博伦号），船舱周围散落着鲸鱼肋骨与当年侥幸登岸却最终渴死在无垠沙海中的水手遗迹。\n\n时至今日，锈蚀斑驳的船壳在海雾风沙吹拂下发出空洞低鸣，宛如大航海时代永不落幕的幽灵船墓园。",
        "is_live": False,
        "source": "Global Folklore Atlas",
        "metric": "S级航海坟场"
    },
    {
        "id": "wf-uk-flannan-isles-lighthouse",
        "region_group": "world_folklore",
        "beacon_kind": "ghost",
        "country_flag": "🇬🇧",
        "location": "英国 · 苏格兰外赫布里底法兰南群岛",
        "era": "1900年12月三名守塔人蒸发案",
        "threat_tier": "北大西洋悬案",
        "rating": 5,
        "title": "法兰南群岛孤岛灯塔案：反锁塔门内停摆的挂钟与人间蒸发的三人",
        "taboo": "无人孤礁四周北大西洋疯狗浪可高达三十余米，严禁非专业船只靠近悬崖旧登陆阶梯。",
        "lat": 58.2881,
        "lon": -7.5875,
        "story": "矗立在苏格兰西北外海荒凉孤礁最高处的艾琳摩尔灯塔，在 1900 年 12 月 15 日夜里被过往轮船发现灯火离奇熄灭。当补给船“赫斯珀勒斯号”顶着风暴于 12 月 26 日艰难靠岸时，眼前的一幕令全船水手毛骨悚然：灯塔大门从内侧妥善关好，厨房桌碗洗净、壁炉灰冷、墙上挂钟停摆，三名经验极其丰富的资深守塔人（马歇尔、麦克阿瑟与杜卡特）竟从整座寸草难藏的小岛上彻底人间蒸发。\n\n更反常的是，按照铁律绝不允许三人同时离开塔楼的守则被打破，衣帽架上唯独留下一套黄色油布雨衣——意味着其中一人在寒冬十二月竟只穿毛衣冲进了大西洋狂涛；而在事发前数日的航海日志传闻与西侧海拔三十余米的悬崖铁栏现场，调查官发现了被巨力拧弯的铁轨与撕裂草皮，当时气象台却并未记录到足以越顶的飓风。\n\n百年来“百尺疯狗浪卷走说”“守塔人精神崩溃互噬说”与孤岛诅咒说众说纷纭，这桩悬案至今高居世界航海未解之谜榜首。",
        "is_live": False,
        "source": "Global Folklore Atlas",
        "metric": "北大西洋悬案"
    },
    {
        "id": "wf-mx-chichen-itza-kukulkan",
        "region_group": "world_folklore",
        "beacon_kind": "ufo",
        "country_flag": "🇲🇽",
        "location": "墨西哥 · 尤卡坦奇琴伊察羽蛇神金字塔",
        "era": "公元800—1200年玛雅托尔特克期",
        "threat_tier": "天文声学神迹",
        "rating": 5,
        "title": "奇琴伊察库库尔坎金字塔：春分羽蛇光影与绿咬鹃鸟鸣声学密码",
        "taboo": "现已全面禁止攀爬金字塔陡峭石阶；神圣献祭天坑（Cenote）深水暗流密布，严禁翻栏。",
        "lat": 20.683,
        "lon": -88.5686,
        "story": "耸立在尤卡坦喀斯特丛林中央的库库尔坎（羽蛇神）阶梯金字塔，四面各有 91 级台阶加顶层神庙恰好等于太阳历 365 天。每年春分与秋分下午日落前，斜射阳光切过九层平台西北棱角，会在北侧巨蛇石雕护栏上精准投下七段起伏游动的等腰三角形光带，宛如一条三十余米长的光影巨蛇自天界蜿蜒游落大地。\n\n更令现代声学工程师震惊的是，站在金字塔正下方拍击双手，高耸的石灰岩阶梯阵列并不会返回普通啪啪声，而是通过精密台阶深度与倾角的声波衍射滤波，化作一声清越悠长、与玛雅圣鸟“凤尾绿咬鹃（Quetzal）”啼鸣声谱几乎完全重合的高频鸟鸣回音；而塔底激光雷达勘探更证实，金字塔正下方竟悬空坐落在一口天然地下水溶洞天坑之上。\n\n玛雅祭司如何将天体历法、声波傅里叶滤波与地下冥界水脉融铸进同一座石构建筑，至今令人叹为观止。",
        "is_live": False,
        "source": "Global Folklore Atlas",
        "metric": "天文声学神迹"
    },
    {
        "id": "wf-ve-catatumbo-lightning",
        "region_group": "world_folklore",
        "beacon_kind": "fireball",
        "country_flag": "🇻🇪",
        "location": "委内瑞拉 · 马拉开波湖卡塔通博河口",
        "era": "史前至今 · 年均百万次雷击",
        "threat_tier": "永恒风暴圣殿",
        "rating": 5,
        "title": "卡塔通博永恒闪电湖：一年三百夜不熄的紫红无声天火",
        "taboo": "夜间湖面雷暴电流密度冠绝地球，严禁无避雷装置的小艇在风暴核心区竖立金属桅杆夜航。",
        "lat": 9.35,
        "lon": -71.7167,
        "story": "在委内瑞拉西北部卡塔通博河注入马拉开波湖的沼泽三角洲上空，每晚日落一小时后便会上演地球上最震撼的大气电学奇观：一年中多达 260 至 300 个夜晚，云层间每分钟迸发出数十道耀眼的紫红与电蓝色巨型闪电弧，单夜放电逾万次，在四百公里外的加勒比海航线上清晰可见却听不到雷声，数百年来被水手称为“马拉开波天然灯塔”。\n\n印第安巴里族神话视其为无数发光火灵与祖先灵魂在夜空聚会；1595 年英国私掠船长弗朗西斯·德雷克爵士企图借夜色奇袭马拉开波城时，正是漫天骤然亮如白昼的永恒闪电暴露了舰队轮廓，令守军成功击退突袭。更离奇的是，1906 年初这片千年不熄的闪电曾毫无征兆地彻底停歇了近三个月，随后伴随厄瓜多尔海底大地震又骤然复燃。\n\n大气物理学家指出安第斯三面环山地形锁住加勒比暖湿气流与沼泽甲烷电离共同促成了这座全球最大对流层臭氧工厂，但其精准如钟表的夜幕点火机制依然迷人。",
        "is_live": False,
        "source": "Global Folklore Atlas",
        "metric": "永恒风暴圣殿"
    },
    {
        "id": "uap-shag-harbour-1967",
        "region_group": "uap_declassified",
        "beacon_kind": "ufo",
        "country_flag": "🇨🇦",
        "location": "加拿大 · 新斯科舍省沙格港海域",
        "era": "1967年10月4日官方USO卷宗",
        "threat_tier": "加拿大国防解密",
        "rating": 5,
        "title": "沙格港 USO 潜海事件：加拿大政府唯一正式定性UFO坠海与水下护航案",
        "taboo": "实证解密档案：加拿大国家档案馆与皇家骑警（RCMP）保留原始警员目击与海军声呐记录。",
        "lat": 43.4939,
        "lon": -65.7069,
        "story": "1967 年 10 月 4 日深夜 11 时 20 分，加拿大新斯科舍省南端沙格港包括三名皇家骑警（RCMP）警官、民航飞行员及数十名渔民在内，同时目击一排闪烁橙黄色序列灯光的 18 米长暗色飞行物以 45 度角呼啸坠入港湾海面。警官以为发生大型客机空难，立即征调渔船在几分钟内赶赴撞击点，却只见该发光体并未沉没，而是在水面漂浮滑行后潜入深海，留下一片厚达数英寸、散发刺鼻硫磺味的诡异亮黄色发光泡沫，而全北美空管与军方当夜竟无一架飞机失踪。\n\n更惊人的后续发生在加拿大海军潜水队与海底声呐网介入之后：美加联军设在谢尔本的绝密海底潜艇监听站（SOSUS）不仅追踪到该水下不明物体（USO）在海底向东北移动了四十公里，还探测到第二个不明水下目标赶来与之汇合悬停，仿佛进行水下救援维修，数日后两枚目标在美加军舰合围下一同高速驶入大西洋深处消失。\n\n加拿大国防部在官方档案中罕见地将此案正式归类为“UFO 事件”且至今未能给出常规航天器或潜艇解释。",
        "is_live": False,
        "source": "Global Folklore Atlas",
        "metric": "加拿大国防解密"
    },
    {
        "id": "uap-jal-1628-alaska",
        "region_group": "uap_declassified",
        "beacon_kind": "ufo",
        "country_flag": "🇺🇸",
        "location": "美国 · 阿拉斯加费尔班克斯高空航路",
        "era": "1986年11月17日 FAA雷达卷宗",
        "threat_tier": "FAA官方雷达实录",
        "rating": 5,
        "title": "日航 JAL 1628 货机伴飞事件：阿拉斯加万米夜空的航母级巨型母舰雷达回波",
        "taboo": "实证解密档案：美国联邦航空管理局（FAA）事故调查处处长约翰·卡拉汉公开保存全套雷达磁带与通话稿。",
        "lat": 64.8378,
        "lon": -147.7164,
        "story": "1986 年 11 月 17 日傍晚，由资深前战斗机飞行员寺内谦寿机长执飞的日本航空 JAL 1628 波音 747 货机，满载红酒自巴黎经冰岛飞越阿拉斯加东北部一万米高空时，驾驶舱左前方骤然出现两艘喷射琥珀色与翠绿色矩形灯阵的方形飞行器，贴近机头至仅数百米距离，喷薄的光焰甚至令飞行员在漆黑驾驶舱内感受到明显热辐射，随后两器瞬间以违背气动惯性的直角跃迁分开。\n\n紧接着在费尔班克斯灯火映衬下，机组三人惊骇地看见左后方夜空中浮现出一艘体型堪比“两艘航空母舰大小”的核桃状巨型暗色母舰轮廓。安克雷奇空管中心与埃尔门多夫空军基地地面远程一次雷达不仅清晰捕获到了波音 747 身旁紧随达 32 分钟之久的巨大未知金属回波，机长为甩开目标执行 360 度大盘旋下降后，该巨型目标依然如影随形，直至另一架联航客机与美军战机奉命抵近确认前才瞬间消失。\n\n前 FAA 事故调查主管随后公开了长达数百页的原始雷达打印带与塔台录音，使其成为民航史上人证与军民双雷达铁证最完备的 UAP 遭遇案之一。",
        "is_live": False,
        "source": "Global Folklore Atlas",
        "metric": "FAA官方雷达实录"
    }
]


def _folklore_title_hash(title: str) -> str:
    head = (title or "").split("：")[0].split(":")[0]
    norm = re.sub(r"[^a-z0-9\u4e00-\u9fff]+", "", head.lower())
    if len(norm) < 4:
        norm = re.sub(r"[^a-z0-9\u4e00-\u9fff]+", "", (title or "").lower())
    return hashlib.sha256(norm.encode("utf-8")).hexdigest()[:20]


def _folklore_coord_hash(lat: Any, lon: Any) -> str:
    try:
        return hashlib.sha256(f"{round(float(lat), 2):.2f}:{round(float(lon), 2):.2f}".encode("utf-8")).hexdigest()[:20]
    except (TypeError, ValueError):
        return ""


def expand_folklore_dossiers(
    dossiers_path: Optional[Path] = None,
    extra_candidates: Optional[List[Dict[str, Any]]] = None,
) -> Dict[str, Any]:
    """Incrementally expand mystery_atlas_dossiers.json deduplicated by ID, normalized title & lat/lon hash."""
    target = dossiers_path or _data_file("mystery_atlas_dossiers.json")
    if target.is_file():
        doc = json.loads(target.read_text(encoding="utf-8"))
    else:
        doc = {"schema": "mystery-atlas.v2", "counts": {}, "total_dossiers": 0, "ley_lines": [], "dossiers": []}
    existing = list(doc.get("dossiers") or [])
    seen_ids = {str(d.get("id") or "").strip() for d in existing if d.get("id")}
    seen_titles = {_folklore_title_hash(str(d.get("title") or "")) for d in existing if d.get("title")}
    seen_coords = {_folklore_coord_hash(d.get("lat"), d.get("lon")) for d in existing}
    seen_coords.discard("")

    candidates: List[Dict[str, Any]] = list(_FOLKLORE_EXPANSION_DOSSIERS)
    if extra_candidates:
        candidates.extend(extra_candidates)
    pack_dirs = [
        Path.home() / ".config" / "fleetops" / "folklore_packs",
        DATA_DIR / "folklore_packs",
    ]
    for pdir in pack_dirs:
        if pdir.is_dir():
            for fp in sorted(pdir.glob("*.json")):
                try:
                    pdoc = json.loads(fp.read_text(encoding="utf-8"))
                    items = pdoc.get("dossiers") if isinstance(pdoc, dict) else pdoc
                    if isinstance(items, list):
                        candidates.extend([x for x in items if isinstance(x, dict)])
                except (OSError, ValueError):
                    continue

    added_ids: List[str] = []
    skipped_dups = 0
    for cand in candidates:
        cid = str(cand.get("id") or "").strip()
        ctitle = str(cand.get("title") or "").strip()
        if not cid or not ctitle or cand.get("lat") is None or cand.get("lon") is None:
            continue
        t_hash = _folklore_title_hash(ctitle)
        c_hash = _folklore_coord_hash(cand.get("lat"), cand.get("lon"))
        if cid in seen_ids or t_hash in seen_titles or (c_hash and c_hash in seen_coords):
            skipped_dups += 1
            continue
        entry = dict(cand)
        entry["is_live"] = False
        existing.append(entry)
        seen_ids.add(cid)
        seen_titles.add(t_hash)
        if c_hash:
            seen_coords.add(c_hash)
        added_ids.append(cid)

    counts = {"southeast_asia": 0, "japan_korea": 0, "world_folklore": 0, "uap_declassified": 0}
    for d in existing:
        rg = str(d.get("region_group") or "")
        if rg in counts:
            counts[rg] += 1
    doc["counts"] = counts
    doc["total_dossiers"] = len(existing)
    doc["dossiers"] = existing
    if added_ids or not target.is_file():
        target.parent.mkdir(parents=True, exist_ok=True)
        tmp = target.with_suffix(".json.tmp")
        tmp.write_text(json.dumps(doc, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        os.replace(tmp, target)
    _DOSSIER_CACHE["path"] = ""
    _DOSSIER_CACHE["doc"] = None
    return {
        "ok": True,
        "path": str(target),
        "added_count": len(added_ids),
        "added_ids": added_ids,
        "skipped_duplicates": skipped_dups,
        "total_dossiers": len(existing),
        "counts": counts,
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
        or (addr.version == 4 and addr.packed[0] == 100 and (addr.packed[1] & 0xC0) == 64)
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
    env = {
        "PATH": os.environ.get("PATH", "/usr/bin:/bin:/usr/sbin:/sbin"),
        "HOME": str(Path.home()),
        "TMPDIR": os.environ.get("TMPDIR", "/tmp"),
    }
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
                res = subprocess.run(
                    cmd,
                    env=env,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    start_new_session=True,
                    timeout=45,
                )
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
    now_utc = _now_utc()
    now_cn = now_utc.astimezone(CST_TZ)
    now_iso = now_utc.strftime("%Y-%m-%dT%H:%M:%SZ")
    now_year = now_cn.year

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

    key = f"{mm:02d}-{dd:02d}"
    payload: Dict[str, Any] = {
        "ok": True,
        "stale": not has_live,
        "collector_mode": _collector_mode_label(),
        "month": mm,
        "day": dd,
        "month_day": key,
        "today_month_day": now_cn.strftime("%m-%d"),
        "collected_on_cst": now_cn.strftime("%Y-%m-%d"),
        "date_label": f"{mm}月{dd}日",
        "updated_at": now_iso,
        "updated_at_cst": now_cn.strftime("%Y-%m-%d %H:%M:%S CST"),
        "live_timestamp_label": format_cst_live_label(now_cn),
        "counts": counts,
        "geo_policy": "title-first-v1",
        "chrono_arcs": chrono_arcs,
        "events": events_out,
    }
    if has_live:
        _write_cache_atomic(cache_path, payload)
    with _HISTORY_LOCK:
        _HISTORY_MEM[key] = (time.monotonic(), _file_mtime(cache_path), payload["collected_on_cst"], payload)
    return payload


def _unpack_history_hit(hit: Any) -> Tuple[float, float, str, Optional[Dict[str, Any]]]:
    if isinstance(hit, tuple):
        if len(hit) == 4 and isinstance(hit[3], dict):
            return float(hit[0]), float(hit[1]), str(hit[2]), hit[3]
        if len(hit) == 2 and isinstance(hit[1], dict):
            doc = hit[1]
            return float(hit[0]), 0.0, str(doc.get("collected_on_cst") or ""), doc
    return 0.0, 0.0, "", None


def get_history_today(month: Optional[int] = None, day: Optional[int] = None, force: bool = False) -> Dict[str, Any]:
    ensure_background_daemon()
    now_cn = _now_cst()
    mm = max(1, min(12, int(month if month is not None else now_cn.month)))
    dd = max(1, min(31, int(day if day is not None else now_cn.day)))
    key = f"{mm:02d}-{dd:02d}"
    today_ymd = now_cn.strftime("%Y-%m-%d")
    is_today_target = (mm == now_cn.month and dd == now_cn.day)
    cpath = _history_cache_path(mm, dd)
    disk_mtime = _file_mtime(cpath)

    if not force:
        with _HISTORY_LOCK:
            hit_ts, hit_mtime, hit_ymd, hit_doc = _unpack_history_hit(_HISTORY_MEM.get(key))
            if (
                hit_doc is not None
                and (disk_mtime <= hit_mtime or hit_mtime == 0.0)
                and (time.monotonic() - hit_ts) < 43200.0
                and hit_doc.get("month_day", key) == key
                and (not is_today_target or not hit_ymd or hit_ymd == today_ymd)
            ):
                return hit_doc
        cached = _read_cache(cpath)
        if (
            cached is not None
            and cached.get("geo_policy") == "title-first-v1"
            and cached.get("month_day", key) == key
        ):
            cached_ymd = str(cached.get("collected_on_cst") or "")
            if not is_today_target or not cached_ymd or cached_ymd == today_ymd:
                with _HISTORY_LOCK:
                    _HISTORY_MEM[key] = (time.monotonic(), disk_mtime, cached_ymd or today_ymd, cached)
                return cached
    return collect_history_today(mm, dd)


def get_world_pulse(force: bool = False) -> Dict[str, Any]:
    ensure_background_daemon()
    now_cn = _now_cst()
    today_md = now_cn.strftime("%m-%d")
    cpath = _wp_cache_path()
    disk_mtime = _file_mtime(cpath)
    max_age = max(600.0, float(REFRESH_INTERVAL_SEC) + 600.0)
    if not force:
        with _WP_LOCK:
            mem_doc = _WP_MEM.get("payload")
            mem_mtime = float(_WP_MEM.get("mtime") or 0.0)
            mem_ts = float(_WP_MEM.get("ts") or 0.0)
            if (
                isinstance(mem_doc, dict)
                and (disk_mtime <= mem_mtime or disk_mtime == 0.0)
                and (time.monotonic() - mem_ts) < max_age
                and mem_doc.get("month_day", today_md) == today_md
            ):
                return mem_doc
        cached = _read_cache(cpath)
        if (
            cached is not None
            and cached.get("month_day", today_md) == today_md
            and (disk_mtime == 0.0 or (time.time() - disk_mtime) < max_age)
        ):
            with _WP_LOCK:
                _WP_MEM["ts"] = time.monotonic()
                _WP_MEM["mtime"] = disk_mtime
                _WP_MEM["month_day"] = str(cached.get("month_day") or today_md)
                _WP_MEM["payload"] = cached
            return cached
    return collect_world_pulse()


def get_mystery_atlas(force: bool = False) -> Dict[str, Any]:
    ensure_background_daemon()
    now_cn = _now_cst()
    today_ymd = now_cn.strftime("%Y-%m-%d")
    cpath = _ma_cache_path()
    disk_mtime = _file_mtime(cpath)
    max_age = max(600.0, float(REFRESH_INTERVAL_SEC) + 600.0)
    if not force:
        with _MA_LOCK:
            mem_doc = _MA_MEM.get("payload")
            mem_mtime = float(_MA_MEM.get("mtime") or 0.0)
            mem_ts = float(_MA_MEM.get("ts") or 0.0)
            if (
                isinstance(mem_doc, dict)
                and (disk_mtime <= mem_mtime or disk_mtime == 0.0)
                and (time.monotonic() - mem_ts) < max_age
                and mem_doc.get("rotation_date", today_ymd) == today_ymd
            ):
                return mem_doc
        cached = _read_cache(cpath)
        if (
            cached is not None
            and cached.get("rotation_date", today_ymd) == today_ymd
            and (disk_mtime == 0.0 or (time.time() - disk_mtime) < max_age)
        ):
            with _MA_LOCK:
                _MA_MEM["ts"] = time.monotonic()
                _MA_MEM["mtime"] = disk_mtime
                _MA_MEM["rotation_date"] = str(cached.get("rotation_date") or today_ymd)
                _MA_MEM["payload"] = cached
            return cached
    return collect_mystery_atlas(rotation_date=today_ymd)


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


def run_cli(argv: Optional[List[str]] = None) -> Dict[str, Any]:
    ap = argparse.ArgumentParser(description="Autonomous edge live collector for World Pulse, Mystery Atlas & History-Today")
    ap.add_argument(
        "--mode",
        choices=("all", "dynamic", "history", "expand-folklore"),
        default="all",
        help="Collection mode: all (default), dynamic (2h war-room + mystery), history (00:05 CST history-today), expand-folklore",
    )
    ap.add_argument("--scheduled", action="store_true", help="Smart LaunchAgent tick: always refresh dynamic layers; force history-today at 00:xx CST or on cross-day wake; weekly expand-folklore on Mondays")
    ap.add_argument("--expand-folklore", action="store_true", help="Run deduplicated folklore archive expansion before collection")
    ap.add_argument("--month", type=int, default=None, help="Explicit month for history-today")
    ap.add_argument("--day", type=int, default=None, help="Explicit day for history-today")
    ap.add_argument("--force", action="store_true", help="Force full live re-collection bypassing disk cache")
    ap.add_argument("--json", action="store_true", help="Print JSON execution summary")
    args = ap.parse_args(argv)

    os.environ["CINEMA_DISABLE_BG_COLLECTOR"] = "1"
    now_cn = _now_cst()
    today_ymd = now_cn.strftime("%Y-%m-%d")
    mm = args.month if args.month is not None else now_cn.month
    dd = args.day if args.day is not None else now_cn.day

    summary: Dict[str, Any] = {
        "ok": True,
        "timestamp_cst": now_cn.strftime("%Y-%m-%d %H:%M:%S CST"),
        "live_timestamp_label": format_cst_live_label(now_cn),
        "proxy": detect_local_proxy() or "direct",
    }

    do_expand = args.expand_folklore or args.mode == "expand-folklore" or (args.scheduled and now_cn.weekday() == 0 and now_cn.hour == 0)
    if do_expand:
        summary["folklore_expansion"] = expand_folklore_dossiers()
        if args.mode == "expand-folklore":
            print(json.dumps(summary, ensure_ascii=False, indent=2))
            return summary

    do_dynamic = args.scheduled or args.mode in ("all", "dynamic")
    if do_dynamic:
        wp = collect_world_pulse()
        ma = collect_mystery_atlas(rotation_date=today_ymd)
        summary["world_pulse"] = {
            "ok": wp["ok"],
            "stale": wp["stale"],
            "month_day": wp.get("month_day"),
            "live_timestamp_label": wp.get("live_timestamp_label"),
            "total_points": wp["total_points"],
            "live_news": len(wp["live_news"]),
            "markets": len(wp["markets"]),
            "chokepoints": len(wp["chokepoints"]),
            "recent_quakes": len(wp["recent_quakes"]),
            "macro_verdict": wp["macro_verdict"],
        }
        summary["mystery_atlas"] = {
            "ok": ma["ok"],
            "stale": ma["stale"],
            "rotation_date": ma.get("rotation_date"),
            "live_timestamp_label": ma.get("live_timestamp_label"),
            "total_dossiers": ma["total_dossiers"],
            "counts": ma["counts"],
            "live_counts": ma["live_counts"],
            "space_weather": ma["space_weather"],
            "first_screen_top3": [x.get("title") for x in (ma.get("featured_first_screen") or [])[:3]],
        }

    do_history = args.mode in ("all", "history")
    if args.scheduled and not do_history:
        cpath = _history_cache_path(mm, dd)
        cached_ht = _read_cache(cpath)
        need_ht = (
            now_cn.hour == 0
            or cached_ht is None
            or cached_ht.get("month_day") != f"{mm:02d}-{dd:02d}"
            or cached_ht.get("collected_on_cst") != today_ymd
            or len(cached_ht.get("events") or []) < 15
        )
        do_history = need_ht

    if do_history:
        ht = collect_history_today(mm, dd) if (args.force or args.scheduled or args.mode in ("all", "history")) else get_history_today(mm, dd, force=False)
        summary["history_today"] = {
            "ok": ht["ok"],
            "stale": ht["stale"],
            "month_day": ht.get("month_day"),
            "date_label": ht.get("date_label"),
            "collected_on_cst": ht.get("collected_on_cst"),
            "counts": ht.get("counts"),
            "top3": [f"{e.get('year_label')} · {e.get('title')}" for e in (ht.get("events") or [])[:3]],
        }

    print(json.dumps(summary, ensure_ascii=False, indent=2))
    return summary


if __name__ == "__main__":
    run_cli()
