#!/usr/bin/env python3
"""
Beyond Sight Studio — Local Web Server (Replay + Live iPhone Stream Proxy)

Serves `web/` on http://localhost:8090, exposes saved `logs/capture_*` recordings
for timeline replay, auto-discovers the iPhone sync server (:8787), and proxies
live RF/RTI frames cleanly to the browser with zero external dependencies.
"""

import datetime
import json
import mimetypes
import socket
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
WEB_DIR = REPO_ROOT / "web"
LOGS_DIR = REPO_ROOT / "logs"

mimetypes.add_type("application/javascript", ".js")
mimetypes.add_type("text/css", ".css")
mimetypes.add_type("application/wasm", ".wasm")


def discover_iphone_server() -> str | None:
    """Checks active IPv4 LAN neighbors for Beyond Sight's :8787 HTTP server."""
    candidates = []
    try:
        out = subprocess.check_output(["arp", "-a"], text=True, timeout=3)
        for line in out.splitlines():
            parts = line.split()
            if len(parts) >= 2 and parts[0].count(".") == 3:
                ip = parts[0]
                if not ip.startswith(("224.", "239.", "255.", "169.254.", "127.")):
                    candidates.append(ip)
    except Exception:
        pass

    for ip in dict.fromkeys(candidates):
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        s.settimeout(0.22)
        try:
            if s.connect_ex((ip, 8787)) == 0:
                return f"http://{ip}:8787"
        finally:
            s.close()
    return None


def fetch_url(url: str, timeout: float = 4.0) -> bytes:
    with urllib.request.urlopen(url, timeout=timeout) as resp:
        return resp.read()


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
            if len(rel) != 2 or rel[1] not in ("snapshot.json", "session_log.jsonl", "status.json"):
                return self._send_json({"error": "invalid capture file"}, 400)
            target = (LOGS_DIR / rel[0] / rel[1]).resolve()
            if not str(target).startswith(str(LOGS_DIR.resolve())) or not target.exists():
                return self._send_json({"error": "not found"}, 404)
            ctype = "application/json" if rel[1].endswith(".json") else "application/x-ndjson"
            return self._send(200, ctype, target.read_bytes())

        if path == "/api/discover":
            return self._send_json({"found": discover_iphone_server()})

        if path == "/api/live":
            qs = urllib.parse.parse_qs(parsed.query)
            target = (qs.get("target") or [""])[0].strip().rstrip("/")
            if not target.startswith("http://"):
                return self._send_json({"error": "invalid target"}, 400)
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
        if not str(file_path).startswith(str(WEB_DIR.resolve())) or not file_path.is_file():
            return self._send(404, "text/plain", b"Not Found")
        ctype, _ = mimetypes.guess_type(str(file_path))
        self._send(200, ctype or "application/octet-stream", file_path.read_bytes())

    def do_POST(self):
        parsed = urllib.parse.urlparse(self.path)
        if parsed.path == "/api/pull":
            qs = urllib.parse.parse_qs(parsed.query)
            target = (qs.get("target") or [""])[0].strip().rstrip("/")
            if not target.startswith("http://"):
                return self._send_json({"error": "invalid target"}, 400)
            try:
                stamp = datetime.datetime.now().strftime("%Y%m%d_%H%M%S")
                out_dir = LOGS_DIR / f"capture_{stamp}"
                out_dir.mkdir(parents=True, exist_ok=True)
                (out_dir / "status.json").write_bytes(fetch_url(f"{target}/status"))
                (out_dir / "snapshot.json").write_bytes(fetch_url(f"{target}/snapshot"))
                (out_dir / "session_log.jsonl").write_bytes(fetch_url(f"{target}/logs"))
                return self._send_json({"saved": out_dir.name})
            except Exception as exc:
                return self._send_json({"error": str(exc)}, 502)
        self._send_json({"error": "not found"}, 404)


def main():
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8090
    server = ThreadingHTTPServer(("127.0.0.1", port), BeyondSightHandler)
    print(f"Beyond Sight Studio running at http://localhost:{port}")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
