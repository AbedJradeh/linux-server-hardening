"""Minimal healthchecks.io stand-in: logs every request path to /tmp/hb.log."""
from http.server import BaseHTTPRequestHandler, HTTPServer


class H(BaseHTTPRequestHandler):
    def _hit(self):
        length = int(self.headers.get("Content-Length") or 0)
        if length:
            self.rfile.read(length)
        with open("/tmp/hb.log", "a", encoding="utf-8") as f:
            f.write(self.path + "\n")
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"OK")

    do_GET = do_POST = _hit

    def log_message(self, *args):
        pass


HTTPServer(("127.0.0.1", 8099), H).serve_forever()
