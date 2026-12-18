"""Compare Admin Explain with observed HTTP Forward without dispatching a proxy request."""
import http.client
import json
import socket
import tempfile
import time
from pathlib import Path

from acme_http01_test import reserve_ports, running, wait_port
from internal_listener_test import BIN, ROOT, request

AUTH = {"X-VHTTPD-Admin-Token": "test-explain"}


def config(gateway, admin, upstream):
    base = (ROOT / "examples/config/internal-listener-v2.toml").read_text()
    return (base.replace("port = 18080", f"port = {gateway}")
            .replace('required_headers.x-client = "demo"', '''required_headers.x-client = "demo"
denied_query_patterns.debug = "yes"
[policies.limits.size]
max_body_bytes = 10''')
            .replace('["policy:security/client"]', '["policy:security/client", "policy:limits/size"]')
            + f'''
[listeners.admin]
protocol = "http"
host = "127.0.0.1"
port = {admin}
[control]
listener = "listener:admin"
token = "test-explain"
[engines.remote]
kind = "proxy"
upstream = "http://127.0.0.1:{upstream}"
[adapters.remote]
kind = "http-handler"
engine = "engine:remote"
[[pipelines]]
id = "gateway.remote"
ingress = "listener:gateway"
match.hosts = ["example.test"]
match.paths = ["/remote"]
match.headers.x-mode = "demo"
match.query.page = ["1"]
egress = "adapter:remote"
''')


def verify(admin, gateway, origin):
    def explain(expected=200, auth=AUTH, **kwargs):
        args = dict(listener="gateway", method="GET", target="/api/orders", host="example.test")
        args.update(kwargs)
        conn = http.client.HTTPConnection("127.0.0.1", admin, timeout=3)
        try:
            conn.request("POST", "/admin/http/explain", json.dumps(args),
                         {**auth, "Content-Type": "application/json"})
            response = conn.getresponse()
            raw = response.read()
            assert response.status == expected, (response.status, raw)
            assert b"private-value" not in raw
            return json.loads(raw)
        finally:
            conn.close()

    explain(403, auth={})
    explain(400, listener="admin")
    explain(400, target="http://example.test/")
    headers = {"X-Client": "demo", "Authorization": "private-value"}
    result = explain()
    assert [s["result"] for s in result["steps"]] == ["forward", "required_header"], result
    assert result["steps"][-1]["status"] == 403
    assert explain(headers=headers)["steps"][-1]["status"] == 200
    assert explain(headers=headers, body_bytes=11)["outcome"] == "body_limit"
    assert explain(headers=headers, target="/api/orders?debug=yes")["outcome"] == "denied_query"
    assert explain(method="POST")["steps"][-1]["result"] == "method"
    assert explain(target="/api/other")["outcome"] == "no_match"
    assert explain(target="/remote", host="wrong")["steps"][-1]["result"] == "host"
    assert explain(target="/remote")["steps"][-1]["result"] == "header"
    assert explain(target="/remote", headers={"X-Mode": "demo"})["steps"][-1]["result"] == "query"
    proxy = explain(target="/remote?page=1&secret=private-value", headers={"X-Mode": "demo"})
    assert proxy["steps"][-1]["kind"] == "proxy", proxy
    origin.settimeout(0.15)
    try:
        origin.accept()
        raise AssertionError("Explain connected to the upstream")
    except socket.timeout:
        pass

    def snapshot():
        status, body = request(admin, AUTH, "/admin/runtime")
        assert status == 200
        return next(item for item in json.loads(body)["listeners"] if item["listener_id"] == "gateway")

    assert snapshot()["http_metrics"]["requests_total"] == 0
    assert request(gateway, {})[0] == 403
    after = snapshot()
    assert after["http_metrics"]["requests_total"] == 1
    sample = after["recent_errors"][0]
    assert sample["pipeline_id"] == "gateway.api" and sample["rejection"] == "required_header", sample
    assert [hop["pipeline"] for hop in sample["hops"]] == ["gateway.api", "api.orders"]
    assert sample["duration_us"] // 1000 == sample["duration_ms"]
    parent, child = sample["hops"]
    assert parent["start_us"] == 0 and parent["duration_us"] == sample["duration_us"]
    assert 0 <= child["start_us"] <= child["start_us"] + child["duration_us"] <= parent["duration_us"]
    code, data = request(admin, AUTH, "/admin/logs?source=request")
    assert code == 200
    entries = [row for row in json.loads(data)["records"]
               if row["observation_id"] == sample["observation_id"]]
    assert len(entries) == 1 and entries[0]["pipeline_id"] == "api.orders"
    print("PASS authenticated Explain, isolated Proxy, observed Forward intervals and application log")


def test_explain():
    with tempfile.TemporaryDirectory() as temp, socket.socket() as origin:
        origin.bind(("127.0.0.1", 0))
        origin.listen()
        gateway, admin = reserve_ports(2)
        root = Path(temp)
        path = root / "config.toml"
        path.write_text(config(gateway, admin, origin.getsockname()[1]))
        with running([BIN, "--config", path], root, "explain.log") as process:
            for port in (admin, gateway):
                wait_port(port, process, time.monotonic() + 8)
            verify(admin, gateway, origin)


if __name__ == "__main__":
    test_explain()
