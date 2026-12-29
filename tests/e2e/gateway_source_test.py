"""Isolated HTTP gateway. VHTTPD_TEST_MMDB optionally points to GeoIP2-Country-Test.mmdb."""
import hashlib
import http.client
import json
import os
from pathlib import Path
import tempfile
import time

from acme_http01_test import reserve_ports, running, wait_port


def verify(binary, root):
    edge, backend, admin = reserve_ports(3)
    db = os.getenv("VHTTPD_TEST_MMDB")
    config = root / "edge.toml"
    text = f'''version = 2
[listeners.admin]
protocol = "http"
host = "127.0.0.1"
port = {admin}
[control]
listener = "listener:admin"
token = "local-gateway-test"
[listeners.edge]
protocol = "http"
transport = "tcp"
host = "127.0.0.1"
port = {edge}
[listeners.edge.client_address]
mode = "xff"
trusted_proxies = ["127.0.0.1/32", "10.0.0.0/8"]
max_hops = 3
max_header_bytes = 64
[listeners.app]
protocol = "http"
transport = "tcp"
host = "127.0.0.1"
port = {backend}
[adapters.allow]
kind = "fixed-response"
[adapters.allow.options]
status = "200"
body = "ok"
[adapters.deny]
kind = "fixed-response"
[adapters.deny.options]
status = "403"
body = "blocked"
[[pipelines]]
id = "office"
ingress = "listener:edge"
match.host_suffixes = ["example.test"]
match.source_cidrs = ["192.0.2.0/24", "2001:db8::/32"]
match.path_regexp = "^/ops$"
egress = "listener:app"
[[pipelines]]
id = "internal"
ingress = "listener:app"
match.source_cidrs = ["192.0.2.0/24", "2001:db8::/32"]
match.paths = ["*"]
egress = "adapter:allow"
[[pipelines]]
id = "internal.deny"
ingress = "listener:app"
match.paths = ["*"]
egress = "adapter:deny"
'''
    if db:
        path = Path(db).resolve()
        text += f'''[network.geoip]
database = "{path}"
sha256 = "{hashlib.sha256(path.read_bytes()).hexdigest()}"
[[pipelines]]
id = "geo"
ingress = "listener:edge"
match.source_countries = ["GB", "JP"]
match.paths = ["/geo"]
egress = "adapter:allow"
'''
    text += '''[[pipelines]]
id = "deny"
ingress = "listener:edge"
match.paths = ["*"]
egress = "adapter:deny"
'''
    config.write_text(text)
    with running([binary, "--config", config], root, "server.log") as proc:
        wait_port(edge, proc, time.monotonic() + 20)

        wait_port(admin, proc, time.monotonic() + 20)

        def explain(peer, chain, target="/ops"):
            conn = http.client.HTTPConnection("127.0.0.1", admin, timeout=5)
            try:
                body = dict(listener="edge", method="GET", target=target, host="example.test",
                            client_ip=peer, headers={"X-Forwarded-For": chain})
                conn.request("POST", "/admin/http/explain", json.dumps(body),
                             {"X-VHTTPD-Admin-Token": "local-gateway-test", "Content-Type": "application/json"})
                response = conn.getresponse()
                raw = response.read()
                assert response.status == 200, raw
                assert chain.encode() not in raw and peer.encode() not in raw
                return [item["result"] for item in json.loads(raw)["steps"]]
            finally:
                conn.close()

        assert explain("127.0.0.1", "192.0.2.8") == ["forward", "matched"]
        assert explain("8.8.8.8", "192.0.2.8")[0] == "source_cidr"
        assert explain("127.0.0.1", "10.0.0.1")[0] == "source_unknown"
        if db:
            assert explain("127.0.0.1", "81.2.69.142", "/geo") == ["path", "matched"]
            assert explain("127.0.0.1", "192.0.2.8", "/geo")[1] == "country_unknown"

        def check(expected, *chain, host="a.example.test:80", port=edge, target="/ops"):
            conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
            try:
                conn.putrequest("GET", target, skip_host=True)
                conn.putheader("Host", host)
                conn.putheader("X-Real-IP", "192.0.2.1")
                for hop in chain:
                    conn.putheader("X-Forwarded-For", hop)
                conn.endheaders()
                response = conn.getresponse()
                assert response.status == expected, (target, chain, host, response.status, response.read())
                assert response.read() == (b"ok" if expected == 200 else b"blocked")
            finally:
                conn.close()

        check(200, "192.0.2.8, 10.1.2.3")
        check(200, "2001:db8::1", host="EXAMPLE.TEST.")
        check(200, "::ffff:192.0.2.3")
        check(403, "192.0.2.8", port=backend)
        check(403, "192.0.2.8", host="badexample.test")
        check(403, "192.0.2.8", target="/ops2")
        check(403, "192.0.2.8, 8.8.8.8")
        check(403, "192.0.2.8", "192.0.2.9")
        check(403, "10.1.2.3")
        check(403, "invalid")
        check(403, "192.0.2.8,10.0.0.1,10.0.0.2,10.0.0.3")
        check(403)
        if db:
            check(200, "81.2.69.142", target="/geo")
            check(200, "2001:218::", target="/geo")
            check(403, "192.0.2.1", target="/geo")
            check(403, "8.8.8.8", target="/geo")


if __name__ == "__main__":
    binary = Path(os.environ.get("VHTTPD_BIN", Path(__file__).resolve().parents[2] / "vhttpd"))
    with tempfile.TemporaryDirectory() as folder:
        verify(binary.resolve(), Path(folder))
    print("PASS gateway source, trusted chain, nested forwarding and explicit denial")
