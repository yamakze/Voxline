"""Loopback fixture for the Swift URLSession import contract."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import sys
import time
from threading import Event


MIB = 1024 * 1024
SIZE = 16 * MIB + 17
second_part = Event()
large_probed = Event()


class Media(BaseHTTPRequestHandler):
    def do_HEAD(self):
        if self.path.startswith("/large"):
            if self.path == "/large":
                if large_probed.is_set():
                    self.send_error(409)
                    return
                large_probed.set()
            self.send_response(200)
            self.send_header("Content-Type", "video/mp4")
            self.send_header("Content-Length", str(SIZE))
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("ETag", '"fixture"')
            self.end_headers()
        else:
            self.send_error(405)

    def do_GET(self):
        if self.path.startswith("/large"):
            span = self.headers.get("Range")
            if not span or self.headers.get("If-Range") != '"fixture"':
                self.send_error(400)
                return
            start, end = map(int, span[6:].split("-"))
            self.send_response(206)
            self.send_header("Content-Range", f"bytes {start}-{end}/{SIZE}")
            self.send_header("ETag", '"changed"' if self.path == "/large-changed" else '"fixture"')
            self.send_header("Content-Length", str(end - start + 1))
            self.end_headers()
            while start <= end:
                n = min(MIB - start % MIB, end + 1 - start)
                self.wfile.write(bytes([start // MIB]) * n)
                start += n
        elif self.path.startswith("/part/"):
            part = int(self.path.split("/")[-1])
            if part == 0 and not second_part.wait(3):
                self.send_error(408)
                return
            if part == 1:
                second_part.set()
            self.send_response(200)
            self.send_header("Content-Length", "1")
            self.end_headers()
            self.wfile.write(bytes([part]))
        elif self.path in ("/oversize", "/unbounded", "/ignores-range"):
            self.send_response(200)
            self.send_header("Content-Type", "audio/mpeg")
            if self.path != "/unbounded":
                self.send_header("Content-Length", str(SIZE))
            self.end_headers()
            try:
                self.wfile.write(bytes(SIZE))
            except (BrokenPipeError, ConnectionResetError):
                # The client must stop reading as soon as the size limit is exceeded.
                return
        elif self.path == "/entry":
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
