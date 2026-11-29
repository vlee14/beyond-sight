#!/usr/bin/env python3
"""
Beyond Sight Studio — Local Web Server (Replay + Live iPhone Stream Proxy)

Serves `web/` on http://localhost:8090, exposes saved `logs/capture_*` recordings
for timeline replay, auto-discovers the iPhone sync server (:8787), and proxies
live RF/RTI frames cleanly to the browser with zero external dependencies.
"""

import datetime
import ipaddress
import json
import mimetypes
import re
import socket
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor, as_completed
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
WEB_DIR = (REPO_ROOT / "web").resolve()
LOGS_DIR = (REPO_ROOT / "logs").resolve()
MAX_PROXY_BYTES = 16 * 1024 * 1024  # 16 MB safety cap

mimetypes.add_type("application/javascript", ".js")
mimetypes.add_type("text/css", ".css")
mimetypes.add_type("application/wasm", ".wasm")

_IPV4_RE = re.compile(r"\b(?:\d{1,3}\.){3}\d{1,3}\b")


class _NoRedirectHandler(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        raise urllib.error.HTTPError(req.full_url, code, f"Redirect blocked: {msg}", headers, fp)


_OPENER = urllib.request.build_opener(_NoRedirectHandler)


def validate_lan_target(raw: str) -> str | None:
    """Strictly validates that `raw` points to a private LAN Beyond Sight sync server on port 8787."""
    parsed = urllib.parse.urlparse(raw.strip().rstrip("/"))
    if parsed.scheme != "http":
        return None
    if parsed.username or parsed.password or parsed.path or parsed.params or parsed.query or parsed.fragment:
        return None
    if parsed.port != 8787:
        return None
    host = parsed.hostname or ""
    try:
        ip = ipaddress.IPv4Address(host)
    except ValueError:
        return None
    if not ip.is_private or ip.is_loopback or ip.is_link_local or ip.is_multicast:
        return None
    return f"http://{ip}:8787"


def _probe_ip(ip: str) -> str | None:
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.settimeout(0.25)
    try:
        if s.connect_ex((ip, 8787)) == 0:
            return f"http://{ip}:8787"
    except OSError:
        return None
    finally:
        s.close()
    return None


def discover_iphone_server() -> str | None:
    """Concurrently checks active IPv4 LAN neighbors for Beyond Sight's :8787 HTTP server."""
    candidates: list[str] = []
    try:
        out = subprocess.check_output(["arp", "-a"], text=True, timeout=3)
        for match in _IPV4_RE.findall(out):
            try:
                ip = ipaddress.IPv4Address(match)
            except ValueError:
                continue
            if ip.is_private and not ip.is_loopback and not ip.is_link_local and not ip.is_multicast:
                candidates.append(str(ip))
    except Exception:
        pass

    unique = list(dict.fromkeys(candidates))
    if not unique:
        return None
    with ThreadPoolExecutor(max_workers=min(24, len(unique))) as ex:
        futures = [ex.submit(_probe_ip, ip) for ip in unique]
        for fut in as_completed(futures):
            res = fut.result()
            if res:
                return res
    return None


def fetch_url(url: str, timeout: float = 4.0) -> bytes:
    with _OPENER.open(url, timeout=timeout) as resp:
        data = resp.read(MAX_PROXY_BYTES + 1)
        if len(data) > MAX_PROXY_BYTES:
            raise ValueError("Remote response exceeded 16 MB safety limit")
        return data


class BeyondSightHandler(BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        return  # Keep terminal output quiet

    def _send(self, code: int, content_type: str, body: bytes):
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def _send_json(self, obj, code: int = 200):
        self._send(code, "application/json; charset=utf-8", json.dumps(obj).encode("utf-8"))

    def do_GET(self):
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path

        if path == "/api/captures":
            captures = []
            if LOGS_DIR.exists():
                captures = sorted(
                    [p.name for p in LOGS_DIR.iterdir() if p.is_dir() and (p / "snapshot.json").exists()],
                    reverse=True,
                )
            return self._send_json({"captures": captures})

        if path.startswith("/api/capture/"):
            rel = path[len("/api/capture/"):].split("/")
            if (
                len(rel) != 2
                or rel[1] not in ("snapshot.json", "session_log.jsonl", "status.json")
                or not rel[0]
                or rel[0] in (".", "..")
                or "\\" in rel[0]
                or Path(rel[0]).name != rel[0]
            ):
                return self._send_json({"error": "invalid capture file"}, 400)
            target = (LOGS_DIR / rel[0] / rel[1]).resolve()
            if not target.is_relative_to(LOGS_DIR) or not target.is_file():
                return self._send_json({"error": "not found"}, 404)
            ctype = "application/json" if rel[1].endswith(".json") else "application/x-ndjson"
            return self._send(200, ctype, target.read_bytes())

        if path == "/api/discover":
            return self._send_json({"found": discover_iphone_server()})

        if path == "/api/live":
            qs = urllib.parse.parse_qs(parsed.query)
            target = validate_lan_target((qs.get("target") or [""])[0])
            if not target:
                return self._send_json({"error": "invalid LAN target (expected http://<private-ip>:8787)"}, 400)
            try:
                # Prefer lightweight /live endpoint; fallback to /snapshot for older iOS builds
                try:
                    data = fetch_url(f"{target}/live", timeout=2.5)
                except urllib.error.HTTPError:
                    data = fetch_url(f"{target}/snapshot", timeout=2.5)
                return self._send(200, "application/json; charset=utf-8", data)
            except Exception as exc:
                return self._send_json({"error": str(exc)}, 502)

        # Static files from web/
        rel_path = "index.html" if path == "/" else path.lstrip("/")
        file_path = (WEB_DIR / rel_path).resolve()
        if not file_path.is_relative_to(WEB_DIR) or not file_path.is_file():
            return self._send(404, "text/plain", b"Not Found")
        ctype, _ = mimetypes.guess_type(str(file_path))
        self._send(200, ctype or "application/octet-stream", file_path.read_bytes())

    def do_POST(self):
        parsed = urllib.parse.urlparse(self.path)
        if parsed.path == "/api/pull":
            qs = urllib.parse.parse_qs(parsed.query)
            target = validate_lan_target((qs.get("target") or [""])[0])
            if not target:
                return self._send_json({"error": "invalid LAN target (expected http://<private-ip>:8787)"}, 400)
            try:
                status_bytes = fetch_url(f"{target}/status")
                snapshot_bytes = fetch_url(f"{target}/snapshot")
                logs_bytes = fetch_url(f"{target}/logs")
                stamp = datetime.datetime.now().strftime("%Y%m%d_%H%M%S")
                out_dir = LOGS_DIR / f"capture_{stamp}"
                out_dir.mkdir(parents=True, exist_ok=True)
                (out_dir / "status.json").write_bytes(status_bytes)
                (out_dir / "snapshot.json").write_bytes(snapshot_bytes)
                (out_dir / "session_log.jsonl").write_bytes(logs_bytes)
                return self._send_json({"saved": out_dir.name})
            except Exception as exc:
                return self._send_json({"error": str(exc)}, 502)
        self._send_json({"error": "not found"}, 404)


def main():
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8090
    server = ThreadingHTTPServer(("127.0.0.1", port), BeyondSightHandler)
    server.daemon_threads = True
    print(f"Beyond Sight Studio running at http://localhost:{port}")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
