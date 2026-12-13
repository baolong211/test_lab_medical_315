#!/usr/bin/env python3
"""Dịch vụ Webhook Sink nội bộ nhận payload cảnh báo từ Alertmanager và lưu bằng chứng."""

from collections import deque
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
import threading
import time

PORT = int(os.environ.get("SINK_PORT", "8080"))
LOG_FILE = "/tmp/alerts.jsonl"
LOCK = threading.Lock()
ALERTS = deque(maxlen=500)


class Handler(BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        return

    def _send_json(self, code, obj):
        body = (json.dumps(obj, ensure_ascii=False) + "\n").encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/health":
            self._send_json(200, {"status": "ok"})
            return
        if self.path == "/alerts":
            with LOCK:
                items = list(ALERTS)
            self._send_json(200, {"count": len(items), "alerts": items})
            return
        self.send_response(404)
        self.end_headers()

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length) if length > 0 else b"{}"
        try:
            payload = json.loads(raw.decode("utf-8"))
        except Exception:
            payload = {"raw": raw.decode("utf-8", errors="replace")}

        record = {
            "received_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
            "path": self.path,
            "payload": payload,
        }
        with LOCK:
            ALERTS.append(record)
            with open(LOG_FILE, "a", encoding="utf-8") as f:
                f.write(json.dumps(record, ensure_ascii=False) + "\n")
        self._send_json(200, {"ok": True})

    def do_DELETE(self):
        if self.path == "/alerts":
            with LOCK:
                ALERTS.clear()
                if os.path.exists(LOG_FILE):
                    os.remove(LOG_FILE)
            self._send_json(200, {"cleared": True})
            return
        self.send_response(404)
        self.end_headers()


if __name__ == "__main__":
    server = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    server.serve_forever()
