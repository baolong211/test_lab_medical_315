#!/usr/bin/env python3
"""Watchdog Dead Man's Switch đặt tại Site B nhận nhịp tim từ Alertmanager Site A."""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
import threading
import time

PORT = int(os.environ.get("WATCHDOG_PORT", "3001"))
LOCK = threading.Lock()
LAST_HB = 0.0
HB_COUNT = 0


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
        if self.path == "/status":
            now = time.time()
            with LOCK:
                cnt = HB_COUNT
                last = LAST_HB
            age = round(now - last, 1) if cnt > 0 else -1
            alive = cnt > 0 and age <= 120
            self._send_json(
                200,
                {
                    "alive": alive,
                    "heartbeat_count": cnt,
                    "seconds_since_heartbeat": age,
                    "last_heartbeat_ts": last,
                },
            )
            return
        self.send_response(404)
        self.end_headers()

    def do_POST(self):
        if self.path == "/watchdog":
            length = int(self.headers.get("Content-Length", "0"))
            if length > 0:
                _ = self.rfile.read(length)
            global LAST_HB, HB_COUNT
            with LOCK:
                LAST_HB = time.time()
                HB_COUNT += 1
            self._send_json(200, {"ok": True})
            return
        self.send_response(404)
        self.end_headers()


if __name__ == "__main__":
    server = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    server.serve_forever()
