#!/usr/bin/env python3
"""Local test server for scripts/DownloadChecks.swift.

Usage: download_check_server.py <file> <MB/s per connection> <port>
Serves <file> with HTTP/1.1 byte ranges and an ETag, throttled per connection.
Paths change the behaviour: /slow/... makes every 3rd connection 10x slower,
/drop/... cuts every 4th connection after 512 KB, /norange/... ignores Range.
"""
import http.server, itertools, os, re, sys, threading, time

PATH = sys.argv[1]
RATE = float(sys.argv[2]) * 1024 * 1024
SIZE = os.path.getsize(PATH)
counter = itertools.count(1)


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def setup(self):
        super().setup()
        self.n = next(counter)

    def do_GET(self):
        mode = self.path.split("/")[1]
        rate = RATE / 10 if mode == "slow" and self.n % 3 == 0 else RATE
        drop = mode == "drop" and self.n % 4 == 0
        header = self.headers.get("Range") if mode != "norange" else None
        start, end, code = 0, SIZE - 1, 200
        if header:
            match = re.match(r"bytes=(\d+)-(\d*)", header)
            start, end, code = int(match[1]), int(match[2]) if match[2] else SIZE - 1, 206
        self.send_response(code)
        self.send_header("Content-Length", str(end - start + 1))
        self.send_header("ETag", '"ksign-test"')
        self.send_header("Accept-Ranges", "bytes")
        if code == 206:
            self.send_header("Content-Range", f"bytes {start}-{end}/{SIZE}")
        self.end_headers()
        with open(PATH, "rb") as f:
            f.seek(start)
            left, sent, began = end - start + 1, 0, time.time()
            try:
                while left:
                    block = f.read(min(65536, left))
                    if drop and sent > 512 * 1024:
                        self.connection.shutdown(2)
                        return
                    self.wfile.write(block)
                    left -= len(block)
                    sent += len(block)
                    ahead = sent / rate - (time.time() - began)
                    if ahead > 0:
                        time.sleep(ahead)
            except (BrokenPipeError, ConnectionResetError):
                pass


http.server.ThreadingHTTPServer.daemon_threads = True
http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[3])), Handler).serve_forever()
