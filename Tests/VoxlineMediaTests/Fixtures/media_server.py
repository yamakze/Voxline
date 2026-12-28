"""Loopback fixture for the Swift URLSession import contract."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import os
import sys
import time
from threading import Event, Lock


MIB = 1024 * 1024
SIZE = 16 * MIB + 17
delay = int(os.getenv("VOXLINE_FIXTURE_LATENCY", "0")) / 1000
rate = int(os.getenv("VOXLINE_FIXTURE_RATE", "0"))
counter = Lock()
sent = 0
second_part = Event()
audio_started = Event()
large_probed = Event()


class Media(BaseHTTPRequestHandler):
    def send_chunk(self, data):
        global sent
        if rate:
            time.sleep(len(data) / (rate * MIB))
        with counter:
            sent += len(data)
        self.wfile.write(data)

    def do_HEAD(self):
        if delay:
            time.sleep(delay)
        if self.path.startswith("/large") or self.path == "/video":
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
        if self.path == "/bytes":
            with counter:
                data = str(sent).encode()
            self.send_response(200)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return
        if delay:
            time.sleep(delay)
        if self.path.startswith("/large") or self.path == "/video":
            span = self.headers.get("Range")
            if not span or self.headers.get("If-Range") != '"fixture"':
                self.send_error(400)
                return
            if self.path == "/large-ignored":
                self.send_response(200)
                self.send_header("Content-Length", str(SIZE))
                self.end_headers()
                # Send only a prefix. Waiting for the whole body would fail as a truncated transfer.
                self.wfile.write(bytes(MIB))
                self.wfile.flush()
                self.connection.settimeout(3)
                try:
                    self.connection.recv(1)
                except (TimeoutError, ConnectionResetError):
                    pass
                return
            start, end = map(int, span[6:].split("-"))
            if self.path == "/video" and not audio_started.wait(3):
                self.send_error(408)
                return
            self.send_response(206)
            self.send_header("Content-Range", f"bytes {start}-{end}/{SIZE}")
            self.send_header("ETag", '"changed"' if self.path == "/large-changed" else '"fixture"')
            self.send_header("Content-Length", str(end - start + 1))
            self.end_headers()
            if self.path == "/video":
                # A valid movie followed by a free atom, large enough to require byte ranges.
                movie = Path(__file__).with_name("multi-audio.mov").read_bytes()
                data = movie + (SIZE - len(movie)).to_bytes(4, "big") + b"free"
                self.send_chunk(data.ljust(SIZE, b"\0")[start:end + 1])
                return
            while start <= end:
                n = min(MIB - start % MIB, end + 1 - start)
                self.send_chunk(bytes([start // MIB]) * n)
                start += n
        elif self.path.startswith("/bulk/"):
            size = 2 * MIB
            self.send_response(200)
            self.send_header("Content-Type", "video/mp4")
            self.send_header("Content-Length", str(size))
            self.end_headers()
            part = int(self.path.split("/")[-1]) % 256
            for _ in range(2):
                self.send_chunk(bytes([part]) * MIB)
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
        elif self.path == "/audio":
            audio_started.set()
            data = Path(__file__).with_name("multi-audio.mov").read_bytes()
            self.send_response(200)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.send_chunk(data)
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
