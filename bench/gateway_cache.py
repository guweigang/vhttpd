"""Loopback gateway cache benchmark. Supply the previous and current binaries."""
import argparse
import http.client
import http.server
from pathlib import Path
import statistics
import sys
import tempfile
import threading
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tests/e2e"))
from acme_http01_test import reserve_ports, running, wait_port


class Origin(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.server.calls += 1
        self.send_response(200)
        self.send_header("Content-Length", "6")
        self.end_headers()
        self.wfile.write(b"public")

    def log_message(self, *args):
        pass


def run_case(binary, explicit, origin, root):
    port, = reserve_ports(1)
    cfg = root / "cache.toml"
    vary = 'vary = ["source_ip"]' if explicit else ""
    cfg.write_text(f'''version = 2
[listeners.web]
protocol = "http"
transport = "tcp"
host = "127.0.0.1"
port = {port}
[listeners.web.client_address]
mode = "xff"
trusted_proxies = ["127.0.0.1/32"]
[resources.cache.edge]
kind = "session-store"
socket = "{root}/edge.sock"
[engines.origin]
kind = "proxy"
upstream = "http://127.0.0.1:{origin.server_port}"
resources = ["resource:cache/edge"]
[adapters.origin]
kind = "http-handler"
engine = "engine:origin"
[policies.cache.page]
ttl_ms = 60000
{vary}
[[pipelines]]
id = "public"
ingress = "listener:web"
match.paths = ["*"]
match.source_cidrs = ["192.0.2.0/24"]
policies = ["policy:cache/page"]
egress = "adapter:origin"
''')
    with running([binary, "--config", cfg], root, "gateway.log") as proc:
        wait_port(port, proc, time.monotonic() + 15)
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
        samples = []
        hits = 0
        try:
            for i in range(-20, 400):
                if i == 0:
                    origin.calls = 0
                    start = time.perf_counter_ns()
                t = time.perf_counter_ns()
                conn.request("GET", "/warm" if i < 0 else "/page",
                             headers={"Host": "cache.test", "X-Forwarded-For": f"192.0.2.{1 + i % 100}"})
                res = conn.getresponse()
                body = res.read()
                if res.status != 200 or body != b"public":
                    raise RuntimeError((res.status, body))
                if i >= 0:
                    hits += res.getheader("X-Vhttpd-Cache") == "hit"
                    samples.append((time.perf_counter_ns() - t) / 1000)
            elapsed = time.perf_counter_ns() - start
        finally:
            conn.close()
        assert origin.calls + hits == 400
        samples.sort()
        return hits, origin.calls, 400e9 / elapsed, samples[199], samples[379], samples[395]


def main():
    cli = argparse.ArgumentParser()
    cli.add_argument("baseline", type=Path)
    cli.add_argument("current", type=Path)
    args = cli.parse_args()
    cases = [("baseline", args.baseline.resolve(), False),
             ("route", args.current.resolve(), False), ("ip", args.current.resolve(), True)]
    results = {name: [] for name, _, _ in cases}
    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Origin) as origin:
        origin.calls = 0
        threading.Thread(target=origin.serve_forever, daemon=True).start()
        try:
            for i in range(6):
                for name, binary, explicit in cases[i % 3:] + cases[:i % 3]:
                    with tempfile.TemporaryDirectory() as folder:
                        row = run_case(binary, explicit, origin, Path(folder))
                        assert row[1] == (1 if name == "route" else 100), (name, row)
                        results[name].append(row)
        finally:
            origin.shutdown()
    print("case hits origin_calls req_per_sec p50_us p95_us p99_us")
    for name, rows in results.items():
        print(name, *(round(statistics.median(col), 2) for col in zip(*rows)))


if __name__ == "__main__":
    main()
