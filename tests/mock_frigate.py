#!/usr/bin/env python3
"""Minimal mock of the Frigate clip API for tests/test_pipeline.sh.

usage: mock_frigate.py <port> <clip.mp4> [hls_dir]

HEAD/GET  /api/<camera>/start/<s>/end/<e>/clip.mp4  → the clip (Content-Length) or 404 for camera "missing"
GET       /api/version                                   → {"version":"0.14","event_size":...}
GET       /vod/<camera>/start/<s>/end/<e>/index.m3u8   → a 2 s fMP4 HLS playlist (404 for camera "missing"), with
          /vod/.../init.mp4 and /vod/.../seg0.m4s        the segments read from hls_dir (ffmpeg -hls_segment_type fmp4)
"""
import os
import re
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

port, clip = int(sys.argv[1]), sys.argv[2]
CLIP = open(clip, "rb").read()
HLS_DIR = sys.argv[3] if len(sys.argv) > 3 else None
LOG = os.environ.get("MOCK_FRIGATE_LOG", "")
PLAYLIST = (
    "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:2\n#EXT-X-MEDIA-SEQUENCE:0\n"
    '#EXT-X-PLAYLIST-TYPE:VOD\n#EXT-X-MAP:URI="init.mp4"\n#EXTINF:2.0,\nseg0.m4s\n#EXT-X-ENDLIST\n'
).encode()


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def _serve(self, head_only=False):
        m = re.match(r"^/api/([^/]+)/start/(-?\d+)/end/(-?\d+)/clip\.mp4$", self.path)
        if LOG:
            with open(LOG, "a") as fh:
                fh.write(f"{self.command} {self.path}\n")
        if not m:
            self._vod(head_only)
            return
        if m.group(1) == "missing":
            self._send(404, b"no clip", head_only)
            return
        self._send(200, CLIP, head_only)

    def _vod(self, head_only):
        """HLS VOD: index.m3u8 + the fMP4 pieces (everything under /vod/...)."""
        m = re.match(r"^/vod/([^/]+)/start/(-?\d+)/end/(-?\d+)/(index\.m3u8|init\.mp4|seg0\.m4s)$", self.path)
        if not m or not HLS_DIR or m.group(1) == "missing":
            self._send(404, b"not found", head_only)
            return
        name = m.group(4)
        if name == "index.m3u8":
            self._send(200, PLAYLIST, head_only, "application/vnd.apple.mpegurl")
            return
        try:
            with open(os.path.join(HLS_DIR, name), "rb") as fh:
                body = fh.read()
        except OSError:
            self._send(404, b"missing segment", head_only)
            return
        self._send(200, body, head_only, "video/mp4")

    def _send(self, code, body, head_only, ctype="video/mp4"):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if not head_only:
            self.wfile.write(body)

    def do_HEAD(self):
        self._serve(head_only=True)

    def do_GET(self):
        if self.path.startswith("/api/version"):
            if LOG:
                with open(LOG, "a") as fh:
                    fh.write(f"GET {self.path}\n")
            self._send(200, b'{"version":"0.14.0","event_size":10}', False)
            return
        self._serve()


ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()
