#!/usr/bin/env python3
"""A stand-in for WebDriverAgent, for testing Pocketpane's control code without an iPhone.

Answers the handful of WDA routes Pocketpane uses, records every request as one JSON line in the log file,
and pretends to be an iPhone SE (375x667 points). Usage:  python3 tools/mock_wda.py PORT LOGFILE
"""
import json
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 18100
LOG = sys.argv[2] if len(sys.argv) > 2 else "mock_wda.log"
SESSION = "MOCK-SESSION-1"


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def reply(self, value, code=200):
        body = json.dumps({"value": value, "sessionId": SESSION}).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def record(self, body):
        with open(LOG, "a") as f:
            f.write(json.dumps({"t": time.time(), "method": self.command, "path": self.path, "body": body}) + "\n")

    def do_GET(self):
        self.record(None)
        if self.path == "/status":
            return self.reply({"ready": True, "os": {"name": "iOS", "version": "27.0"}, "build": {"version": "mock"}})
        if self.path == f"/session/{SESSION}/window/size":
            return self.reply({"width": 375, "height": 667})
        self.reply({"error": "unknown command", "message": self.path}, 404)

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length) if length else b""
        body = json.loads(raw) if raw else None
        self.record(body)
        if self.path == "/session":
            return self.reply({"sessionId": SESSION, "capabilities": {}})
        if self.path.startswith("/session/") and not self.path.startswith(f"/session/{SESSION}/"):
            return self.reply({"error": "invalid session id", "message": "Session does not exist"}, 404)
        known = ["/appium/settings", "/actions", "/wda/keys", "/wda/pressButton", "/wda/performIoHidEvent", "/wda/lock", "/wda/unlock"]
        if any(self.path.endswith(k) for k in known):
            time.sleep(0.02)  # a real phone takes a little while
            return self.reply(None)
        self.reply({"error": "unknown command", "message": self.path}, 404)


if __name__ == "__main__":
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
