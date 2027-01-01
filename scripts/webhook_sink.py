#!/usr/bin/env python3
"""Tiny Alertmanager webhook receiver.

Writes every delivered alert group to a JSONL file so a demonstration can show
that the alert left Prometheus and arrived somewhere else.
"""
import json
import os
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PATH = sys.argv[1] if len(sys.argv) > 1 else "/tmp/alerts.jsonl"
PORT = int(os.environ.get("SINK_PORT", "8080"))


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(n).decode("utf-8", "replace")
        with open(PATH, "a") as fh:
            fh.write(body.replace("\n", " ") + "\n")
        self.send_response(200)
        self.send_header("Content-Length", "2")
        self.end_headers()
        self.wfile.write(b"ok")

    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Length", "2")
        self.end_headers()
        self.wfile.write(b"ok")


if __name__ == "__main__":
    ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()
