"""Run one gateway with an in-process app and an external HTTP origin."""
import http.client
import http.server
import os
from pathlib import Path
import tempfile
import threading
import time

from acme_http01_test import reserve_ports, running, wait_port


class Echo(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("X-Test-Origin", self.headers["Host"])
        self.send_header("X-Test-Path", self.path)
        self.end_headers()
        self.wfile.write(body)


def verify(binary, folder, origin):
    edge, dest = reserve_ports(2)
    cfg = folder / "forward.toml"
    cfg.write_text(f'''version = 2
[listeners.edge]
protocol = "http"
transport = "tcp"
host = "127.0.0.1"
port = {edge}
[listeners.app]
protocol = "http"
transport = "tcp"
host = "127.0.0.1"
port = {dest}
[engines.echo]
kind = "proxy"
upstream = "http://127.0.0.1:{origin}"
preserve_host = true
[adapters.echo]
kind = "http-handler"
engine = "engine:echo"
[policies.security.app]
required_headers.x-token = "present"
[[pipelines]]
id = "edge.direct"
ingress = "listener:edge"
match.paths = ["/remote"]
egress = "adapter:echo"
[[pipelines]]
id = "edge.forward"
ingress = "listener:edge"
match.paths = ["*"]
egress = "listener:app"
[[pipelines]]
id = "app.http"
ingress = "listener:app"
match.paths = ["*"]
policies = ["policy:security/app"]
egress = "adapter:echo"
''')
    with running([binary, "--config", cfg], folder, "server.log") as proc:
        wait_port(edge, proc, time.monotonic() + 20)
        for path, token, expected in [
            ("/local?q=1", "missing", 403),
            ("/local?q=2", "present", 200),
            ("/remote?q=3", "missing", 200),
        ]:
            conn = http.client.HTTPConnection("127.0.0.1", edge, timeout=8)
            try:
                data = b"hello\x00world"
                conn.request("POST", path, body=data, headers={
                    "Host": "example.test", "X-Token": token, "Content-Type": "application/octet-stream",
                })
                res = conn.getresponse()
                assert res.status == expected, (res.status, path)
                if expected == 200:
                    assert res.read() == data
                    assert res.getheader("X-Test-Origin") == "example.test"
                    assert res.getheader("X-Test-Path") == path
            finally:
                conn.close()


if __name__ == "__main__":
    binary = Path(os.environ.get("VHTTPD_BIN", Path(__file__).resolve().parents[2] / "vhttpd"))
    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Echo) as echo, tempfile.TemporaryDirectory() as root:
        threading.Thread(target=echo.serve_forever, daemon=True).start()
        try:
            verify(binary.resolve(), Path(root), echo.server_port)
        finally:
            echo.shutdown()
    print("PASS mixed forward and proxy with target policy, binary body, host and query")
