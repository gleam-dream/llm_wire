"""A loopback server for the failures of a classification call."""

import json
import socket
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class Fixture(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self):
        super().__init__(("127.0.0.1", 0), Handler)
        self.lock = threading.Lock()
        self.calls = 0
        self.disconnected = 0


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def reply(self, code, body, extra=None):
        data = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        for key, value in (extra or {}).items():
            self.send_header(key, value)
        self.end_headers()
        self.wfile.write(data)
        self.wfile.flush()

    def do_POST(self):
        self.rfile.read(int(self.headers.get("Content-Length", "0")))
        if self.path == "/stats":
            with self.server.lock:
                data = {
                    "calls": self.server.calls,
                    "disconnected": self.server.disconnected,
                }
            self.reply(200, data)
            return
        if self.headers.get("Authorization") != "Bearer test-key":
            self.reply(401, {"error": "invalid fixture key"})
            return
        with self.server.lock:
            self.server.calls += 1
        try:
            if self.path == "/hold":
                self.connection.settimeout(5)
                if self.connection.recv(1) == b"":
                    with self.server.lock:
                        self.server.disconnected += 1
                self.close_connection = True
                return
            if self.path == "/drop":
                self.send_response(200)
                self.send_header("Content-Length", "10000")
                self.end_headers()
                self.wfile.write(b'{"model":')
                self.wfile.flush()
                self.close_connection = True
                return
            if self.path == "/large":
                self.reply(200, b"x" * 4096)
                return
            if self.path == "/headers":
                self.reply(200, {}, {"X-Long": "x" * 4096})
                return
            if self.path == "/redirect":
                self.reply(307, {}, {"Location": "/v1/systemone"})
                return
            if self.path == "/busy":
                self.reply(
                    429, {"error": "private diagnostic body"}, {"Retry-After": "9"}
                )
                return
            self.reply(404, {})
        except (BrokenPipeError, ConnectionResetError, socket.timeout):
            self.close_connection = True


if __name__ == "__main__":
    service = Fixture()
    worker = threading.Thread(target=service.serve_forever, daemon=True)
    worker.start()
    print(f"http://127.0.0.1:{service.server_port}", flush=True)
    sys.stdin.readline()
    service.shutdown()
    service.server_close()
    print("stopped", flush=True)
