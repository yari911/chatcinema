#!/usr/bin/env python3
"""Standalone multi-threaded edge HTTP server for ChatCinema World Pulse & Mystery Atlas.

Pure Python 3.9+ standard library only (zero external runtime dependencies).
Serves:
  - GET /healthz
  - GET /api/v2/status
  - GET /api/v2/world-pulse  (supports ?force=1 / ?refresh=1)
  - GET /api/v2/mystery-atlas (supports ?force=1 / ?refresh=1)
  - GET /api/v2/history-today (supports ?month=MM&day=DD&force=1&refresh=1)
  - GET / HEAD /api/v2/media-proxy (SSRF-guarded public media cache w/ Range 206)
Supports ETag/304 conditional responses, optional gzip compression, HEAD, and Content-Length.
"""
from __future__ import annotations

import argparse
import datetime as dt
import gzip
import hashlib
import http.server
import json
import os
from pathlib import Path
import re
import socketserver
import sys
import urllib.parse
from typing import Any, Dict

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

import home_world_collector as collector  # noqa: E402


_MEDIA_RANGE_RE = re.compile(r"^bytes=(\d*)-(\d*)$")
_STATIC_MIMES = {
    ".mp4": "video/mp4",
    ".m4v": "video/mp4",
    ".mov": "video/quicktime",
    ".webp": "image/webp",
    ".jpg": "image/jpeg",
    ".jpeg": "image/jpeg",
    ".png": "image/png",
}


def _make_handler(enable_bg: bool):
    class WorldPulseHandler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt: str, *args: Any) -> None:  # noqa: A002
            if os.environ.get("CHATCINEMA_SERVER_QUIET") == "1":
                return
            sys.stderr.write(f"[world-pulse] {self.client_address[0]} - {fmt % args}\n")

        def _send_json(self, payload: Dict[str, Any], status: int = 200) -> None:
            raw = json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
            etag = '"' + hashlib.sha256(raw).hexdigest()[:16] + '"'
            if self.command in ("GET", "HEAD") and self.headers.get("If-None-Match") == etag:
                self.send_response(304)
                self.send_header("ETag", etag)
                self.send_header("Content-Length", "0")
                self.send_header("Connection", "close")
                self.end_headers()
                return

            accept_enc = (self.headers.get("Accept-Encoding") or "").lower()
            use_gzip = "gzip" in accept_enc and len(raw) >= 512
            body = gzip.compress(raw, compresslevel=5) if use_gzip else raw

            self.send_response(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            if use_gzip:
                self.send_header("Content-Encoding", "gzip")
                self.send_header("Vary", "Accept-Encoding")
            self.send_header("ETag", etag)
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Connection", "close")
            self.end_headers()
            if self.command != "HEAD":
                try:
                    self.wfile.write(body)
                except (BrokenPipeError, ConnectionResetError, OSError):
                    pass

        def do_GET(self) -> None:
            parsed = urllib.parse.urlsplit(self.path)
            path = parsed.path.rstrip("/") or "/"
            qs = urllib.parse.parse_qs(parsed.query)
            force = any(
                (qs.get(k, ["0"])[0] or "").strip().lower() in ("1", "true", "yes")
                for k in ("force", "refresh")
            )

            if path == "/healthz":
                self._send_json({"ok": True, "service": "chatcinema-world-pulse"})
                return
            if path == "/api/v2/status":
                now_iso = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
                self._send_json({
                    "ok": True,
                    "service": "chatcinema-world-pulse",
                    "collector_mode": "local-autonomous",
                    "background_refresh": enable_bg,
                    "refresh_interval_sec": collector.REFRESH_INTERVAL_SEC,
                    "timestamp": now_iso,
                })
                return
            if path == "/api/v2/world-pulse":
                self._send_json(collector.get_world_pulse(force=force))
                return
            if path == "/api/v2/mystery-atlas":
                self._send_json(collector.get_mystery_atlas(force=force))
                return
            if path == "/api/v2/history-today":
                try:
                    mm = int(qs.get("month", [""])[0]) if qs.get("month", [""])[0] else None
                    dd = int(qs.get("day", [""])[0]) if qs.get("day", [""])[0] else None
                except ValueError:
                    mm, dd = None, None
                self._send_json(collector.get_history_today(month=mm, day=dd, force=force))
                return
            if path == "/api/v2/media-proxy":
                self._serve_media_proxy(qs)
                return
            self._send_json({"ok": False, "error": "Not found"}, status=404)

        def _serve_media_proxy(self, qs: Dict[str, Any]) -> None:
            raw_url = qs.get("url", [""])[0]
            kind = qs.get("kind", ["image"])[0]
            if not raw_url:
                self._send_json({"ok": False, "error": "Missing url"}, status=400)
                return
            try:
                cached_path, ctype = collector.fetch_or_cache_media(raw_url, kind=kind, allow_transcode=True)
            except PermissionError:
                self._send_json({"ok": False, "error": "Forbidden media host"}, status=403)
                return
            if cached_path is None or not cached_path.is_file():
                self._send_json({"ok": False, "error": "Media unavailable"}, status=404)
                return
            total = cached_path.stat().st_size
            range_hdr = self.headers.get("Range") or ""
            start, end = 0, max(0, total - 1)
            status_code = 200
            if range_hdr:
                m = _MEDIA_RANGE_RE.match(range_hdr.strip())
                if m:
                    s_raw, e_raw = m.group(1), m.group(2)
                    if s_raw == "" and e_raw != "":
                        n = min(total, int(e_raw))
                        start = max(0, total - n)
                        end = max(0, total - 1)
                    else:
                        start = int(s_raw) if s_raw else 0
                        end = min(total - 1, int(e_raw)) if e_raw else (total - 1)
                    if start > end or start >= total:
                        self.close_connection = True
                        self.send_response(416)
                        self.send_header("Content-Range", f"bytes */{total}")
                        self.send_header("Accept-Ranges", "bytes")
                        self.send_header("Content-Length", "0")
                        self.send_header("Connection", "close")
                        self.end_headers()
                        return
                    status_code = 206
            length = (end - start + 1) if total > 0 else 0
            self.close_connection = True
            self.send_response(status_code)
            if status_code == 206:
                self.send_header("Content-Range", f"bytes {start}-{end}/{total}")
            self.send_header("Content-Type", ctype or "application/octet-stream")
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("Cache-Control", "public, max-age=86400")
            self.send_header("Content-Length", str(length))
            self.send_header("Connection", "close")
            self.end_headers()
            if self.command == "HEAD" or length == 0:
                return
            try:
                with cached_path.open("rb") as f:
                    f.seek(start)
                    rem = length
                    while rem > 0:
                        buf = f.read(min(65536, rem))
                        if not buf:
                            break
                        self.wfile.write(buf)
                        rem -= len(buf)
            except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError, OSError):
                pass

        def do_HEAD(self) -> None:
            self.do_GET()

    return WorldPulseHandler


class ThreadedWorldPulseServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True
    request_queue_size = 64


def create_server(host: str, port: int, enable_bg: bool = True) -> ThreadedWorldPulseServer:
    if enable_bg:
        collector.ensure_background_daemon()
    return ThreadedWorldPulseServer((host, port), _make_handler(enable_bg))


def main() -> int:
    cfg = collector.load_runtime_config()
    scfg = cfg.get("server") if isinstance(cfg.get("server"), dict) else {}
    default_host = os.environ.get("CHATCINEMA_BIND_HOST") or str(scfg.get("bind_host") or "127.0.0.1")
    default_port = int(os.environ.get("CHATCINEMA_BIND_PORT") or scfg.get("bind_port") or 18880)

    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--host", default=default_host, help="Bind interface (default from config or 127.0.0.1)")
    ap.add_argument("--port", type=int, default=default_port, help="Listen port (default 18880)")
    ap.add_argument("--no-daemon", action="store_true", help="Disable background collector thread")
    args = ap.parse_args()

    srv = create_server(args.host, args.port, enable_bg=not args.no_daemon)
    print(f"ChatCinema World Pulse server listening on http://{args.host}:{srv.server_address[1]}", flush=True)
    try:
        srv.serve_forever(poll_interval=1.0)
    except KeyboardInterrupt:
        pass
    finally:
        srv.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
