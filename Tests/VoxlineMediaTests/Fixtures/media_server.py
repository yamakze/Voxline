"""Loopback fixture for the Swift URLSession import contract."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import sys
import time


class Media(BaseHTTPRequestHandler):
    def do_HEAD(self):
        self.send_error(405)

    def do_GET(self):
        if self.path == "/entry":
            self.send_response(302)
            self.send_header("Location", "/media")
            self.end_headers()
        elif self.path == "/media":
            partial = self.headers.get("Range") == "bytes=0-0"
            self.send_response(206 if partial else 200)
            self.send_header("Content-Type", "audio/mpeg")
            self.send_header("Content-Disposition", 'attachment; filename="Weekly Talk.mp3"')
            self.send_header("Content-Length", "1" if partial else "5")
            if partial:
                self.send_header("Content-Range", "bytes 0-0/5")
            self.end_headers()
            self.wfile.write(b"a" if partial else b"audio")
        elif self.path == "/pending":
            Path(sys.argv[1]).touch()
            time.sleep(10)
        else:
            self.send_error(404)

    def log_message(self, *args):
        pass


with ThreadingHTTPServer(("127.0.0.1", 0), Media) as server:
    print(server.server_port, flush=True)
    server.serve_forever()
