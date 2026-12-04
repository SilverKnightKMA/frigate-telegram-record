#!/usr/bin/env python3
"""Minimal mock of the Telegram Bot API for tests/test_telegram.sh.

usage: mock_telegram.py <port> <scenario.json> <requests.log>

scenario.json maps a method name to a list of responses, consumed in order (the last one repeats):
    {"sendVideo": [{"code": 500, "body": "{\"ok\":false}"}, {"code": 200, "body": "{\"ok\":true,\"result\":{\"message_id\":777}}"}],
     "default":    {"code": 200, "body": "{\"ok\":true,\"result\":{\"message_id\":1}}"}}
Every request is appended to requests.log as "<method> <path> <body-bytes>" (path includes the bot token).
"""
import json
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

port, scenario_file, log_file = int(sys.argv[1]), sys.argv[2], sys.argv[3]
with open(scenario_file) as fh:
    SCENARIO = json.load(fh)
COUNTERS = {}
LOCK = __import__("threading").Lock()


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):  # quiet
        pass

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        if length:
            self.rfile.read(length)
        method = self.path.rstrip("/").rsplit("/", 1)[-1]
        with LOCK:
            with open(log_file, "a") as fh:
                fh.write(f"{method} {self.path} {length}\n")
            idx = COUNTERS.get(method, 0)
            COUNTERS[method] = idx + 1
        responses = SCENARIO.get(method) or [SCENARIO.get("default", {"code": 200, "body": '{"ok":true,"result":{"message_id":1}}'})]
        resp = responses[min(idx, len(responses) - 1)]
        body = resp.get("body", "").encode()
        self.send_response(resp.get("code", 200))
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()
