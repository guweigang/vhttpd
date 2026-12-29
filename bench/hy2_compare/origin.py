"""Temporary loopback-only fixture. Bind, drop privileges, then serve fixed bytes."""

import http.server
import os
import socket
import ssl


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Length", "9515")
        self.end_headers()
        self.wfile.write(b"A" * 9515)


class Server(http.server.ThreadingHTTPServer):
    request_queue_size = 64

    def get_request(self):
        sock, addr = super().get_request()
        sock.settimeout(10)
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        return context.wrap_socket(
            sock, server_side=True, do_handshake_on_connect=False
        ), addr

    def handle_error(self, *args):
        pass


with Server(("127.0.0.1", 443), Handler) as server:
    if os.geteuid() == 0:
        os.setgroups([])
        os.setgid(int(os.environ["SUDO_GID"]))
        os.setuid(int(os.environ["SUDO_UID"]))
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain("cert.pem", "key.pem")
    print(os.getpid(), flush=True)
    server.serve_forever()
