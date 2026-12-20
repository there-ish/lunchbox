#!/usr/bin/env python3
"""Stands in for Healthchecks.io in the VM tests: logs each ping (path and JSON body) as one line of
JSON to the file given, and answers OK. Listens on 127.0.0.1 only; QEMU's user network lets a test VM
reach it at 10.0.2.2."""
import json
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer

LOG = sys.argv[2]


class Ping(BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode("utf-8", "replace")
        try:
            body = json.loads(body)
        except ValueError:
            pass
        with open(LOG, "a") as f:
            f.write(json.dumps({"path": self.path, "body": body}) + "\n")
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"OK")

    do_GET = do_POST

    def log_message(self, *args):
        pass


HTTPServer(("127.0.0.1", int(sys.argv[1])), Ping).serve_forever()
