#!/usr/bin/env python3
import os
from http.server import BaseHTTPRequestHandler, HTTPServer

class H(BaseHTTPRequestHandler):
    def _fail(self):
        body = b"stub 500"
        self.send_response(500)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def do_GET(self):
        self._fail()
    def do_POST(self):
        self._fail()
    def log_message(self, *a):
        pass

if __name__ == "__main__":
    port = int(os.environ.get("AC_PORT", "0"))
    HTTPServer(("127.0.0.1", port), H).serve_forever()
