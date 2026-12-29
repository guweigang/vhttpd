"""Verify source-partitioned cache hits and streaming with a real proxy origin."""
import hashlib
import http.client
import http.server
import os
from pathlib import Path
import socket
import ssl
import subprocess
import tempfile
import threading
import time

from acme_http01_test import reserve_ports, running, wait_port
from proxy_test import Origin, ROOT, exercise_upload


class CountingOrigin(Origin):
    def do_GET(self):
        self.server.calls += 1
        body = f"{self.headers.get('X-Forwarded-For')}:{self.server.calls}".encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def verify(binary, root, origin, tls):
    port, = reserve_ports(1)
    cfg = root / "policy.toml"
    context = None
    geo = ""
    if path := os.getenv("VHTTPD_TEST_MMDB"):
        db = Path(path).resolve()
        geo = f'''[network.geoip]
database = "{db}"
sha256 = "{hashlib.sha256(db.read_bytes()).hexdigest()}"
[policies.cache.country]
ttl_ms = 30000
vary = ["source_country"]
[[pipelines]]
id = "country"
ingress = "listener:web"
match.paths = ["/geo"]
policies = ["policy:cache/country"]
egress = "adapter:origin"
'''
    config = f'''version = 2
[listeners.web]
protocol = "http"
transport = "tcp"
host = "127.0.0.1"
port = {port}
[listeners.web.client_address]
mode = "xff"
trusted_proxies = ["127.0.0.1/32", "10.0.0.0/8"]
[resources.cache.edge]
kind = "session-store"
socket = "{root}/cache.sock"
[engines.origin]
kind = "proxy"
upstream = "http://127.0.0.1:{origin.server_port}"
resources = ["resource:cache/edge"]
[adapters.origin]
kind = "http-handler"
engine = "engine:origin"
[adapters.buffered]
kind = "fixed-response"
options.status = "204"
[adapters.deny]
kind = "fixed-response"
options.status = "403"
options.body = "denied"
{geo}
[policies.cache.shared]
ttl_ms = 30000
[policies.cache.short]
ttl_ms = 30000
vary = ["source_ip"]
[[pipelines]]
id = "preview"
ingress = "listener:web"
match.paths = ["/shared"]
match.source_cidrs = ["192.0.2.0/24"]
policies = ["policy:cache/shared"]
egress = "adapter:origin"
[[pipelines]]
id = "public"
ingress = "listener:web"
match.paths = ["/shared"]
policies = ["policy:cache/shared"]
egress = "adapter:origin"
[[pipelines]]
id = "office"
ingress = "listener:web"
match.paths = ["*"]
match.source_cidrs = ["192.0.2.0/24"]
match.headers.x-forwarded-for = "*"
policies = ["policy:cache/short"]
egress = "adapter:origin"
[[pipelines]]
id = "forbidden-upload"
ingress = "listener:web"
match.paths = ["/upload", "/chunk-upload"]
match.source_cidrs = ["198.51.100.0/24"]
egress = "adapter:deny"
[[pipelines]]
# If the preview loses the peer or trusts the wrong hop, it chooses this
# non-streaming fallback and the first-block handshake cannot complete.
id = "buffered"
ingress = "listener:web"
match.paths = ["/upload", "/chunk-upload"]
egress = "adapter:buffered"
[[pipelines]]
id = "deny"
ingress = "listener:web"
match.paths = ["*"]
egress = "adapter:deny"
'''
    if tls:
        key, cert = root / "key.pem", root / "cert.pem"
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                        "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost",
                        "-keyout", key, "-out", cert], check=True, stderr=subprocess.PIPE)
        context = ssl.create_default_context(cafile=str(cert))
        config += f'\n[listeners.web.tls]\nenabled = true\ncert = "{cert}"\ncert_key = "{key}"\n'
    cfg.write_text(config)
    origin.calls = 0
    with running([binary, "--config", cfg], root, "server.log") as proc:
        wait_port(port, proc, time.monotonic() + 20)

        def fetch(ip, expected, hit=False, host="demo.test", target="/item?id=1", **extra):
            conn = (http.client.HTTPSConnection("localhost", port, context=context, timeout=5)
                    if tls else http.client.HTTPConnection("127.0.0.1", port, timeout=5))
            try:
                conn.request("GET", target, headers={"Host": host, "X-Forwarded-For": ip, **extra})
                res = conn.getresponse()
                body = res.read().decode()
                assert body == expected, (body, expected, res.status, res.headers)
                assert res.status == (403 if expected == "denied" else 200)
                assert (res.getheader("X-Vhttpd-Cache") == "hit") == hit, res.headers
            finally:
                conn.close()

        fetch("192.0.2.1", "192.0.2.1:1")
        fetch("::ffff:192.0.2.1, 10.0.0.1", "192.0.2.1:1", True)
        fetch("192.0.2.2", "192.0.2.2:2")
        fetch("192.0.2.1", "192.0.2.1:3", host="other.test")
        fetch("192.0.2.1", "192.0.2.1:4", Authorization="Bearer test")
        fetch("192.0.2.1", "192.0.2.1:5", Cookie="session=test")
        fetch("198.51.100.1", "denied")
        fetch("bad", "denied")
        fetch("192.0.2.1", "192.0.2.1:1", True)
        assert origin.calls == 5
        # The counted origin identifies which request filled a cache entry.
        fetch("192.0.2.1", "192.0.2.1:6", target="/shared")
        fetch("192.0.2.2", "192.0.2.1:6", True, target="/shared")
        fetch("198.51.100.1", "198.51.100.1:7", target="/shared")
        fetch("198.51.100.2", "198.51.100.1:7", True, target="/shared")
        fetch("192.0.2.3", "192.0.2.1:6", True, target="/shared")
        assert origin.calls == 7
        if geo:
            fetch("81.2.69.142", "81.2.69.142:8", target="/geo")
            fetch("81.2.69.143", "81.2.69.142:8", True, target="/geo")
            fetch("2001:218::", "2001:218:::9", target="/geo")
            fetch("192.0.2.1", "192.0.2.1:10", target="/geo")
            fetch("192.0.2.1", "192.0.2.1:11", target="/geo")
            assert origin.calls == 11

        sock = socket.create_connection(("127.0.0.1", port), timeout=5)
        if tls:
            sock = context.wrap_socket(sock, server_hostname="localhost")
        with sock:
            sock.sendall(b"PUT /upload HTTP/1.1\r\nHost: demo.test\r\nContent-Length: 67108864\r\n"
                         b"X-Forwarded-For: 198.51.100.1\r\nExpect: 100-continue\r\n\r\n")
            with sock.makefile("rb") as stream:
                line = stream.readline()
                assert b" 403 " in line, line
        for chunked in [False, True]:
            exercise_upload(port, context, chunked=chunked, xff="192.0.2.1, 10.0.0.1")


if __name__ == "__main__":
    binary = Path(os.environ.get("VHTTPD_BIN", ROOT / "vhttpd")).resolve()
    with tempfile.TemporaryDirectory() as temp, http.server.ThreadingHTTPServer(("127.0.0.1", 0), CountingOrigin) as origin:
        threading.Thread(target=origin.serve_forever, daemon=True).start()
        try:
            for tls in [False, True]:
                verify(binary, Path(temp), origin, tls)
        finally:
            origin.shutdown()
    print("PASS cache partitioning, bypass, early denial and source-aware HTTP/HTTPS streaming")
