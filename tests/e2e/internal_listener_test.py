"""Exercise real HTTP -> internal -> internal Forward and TCP compatibility."""
import http.client
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time

from acme_http01_test import reserve_ports, running, wait_port

ROOT = Path(__file__).resolve().parents[2]
BIN = Path(os.getenv("VHTTPD_BIN", ROOT / "vhttpd")).resolve()


def request(port, headers, path="/api/orders"):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=3)
    try:
        conn.request("GET", path, headers=headers)
        response = conn.getresponse()
        return response.status, response.read()
    finally:
        conn.close()


def test_internal_listener():
    source = (ROOT / "examples/config/internal-listener-v2.toml").read_text()
    gateway, api, admin = reserve_ports(3)
    source = source.replace("port = 18080", f"port = {gateway}")
    chain = source.replace('egress = "listener:api"', 'egress = "listener:middle"') + """
[listeners.middle]
protocol = "http"
transport = "internal"
[[pipelines]]
id = "middle.api"
ingress = "listener:middle"
match.paths = ["*"]
egress = "listener:api"
"""
    tcp = source.replace('transport = "internal"', f'transport = "tcp"\nhost = "127.0.0.1"\nport = {api}')
    managed = source + f"""
[listeners.admin]
protocol = "http"
host = "127.0.0.1"
port = {admin}
[control]
listener = "listener:admin"
token = "internal-test"
"""
    with tempfile.TemporaryDirectory() as temp:
        root = Path(temp)
        for mode, cfg in (("internal", source), ("chain", chain), ("tcp", tcp), ("managed", managed)):
            path = root / "config.toml"
            path.write_text(cfg)
            with running([BIN, "--config", path], root, mode + ".log") as process:
                wait_port(gateway, process, time.monotonic() + 8)
                assert request(gateway, {"X-Client": "demo"}) == (200, b"local orders")
                assert request(gateway, {})[0] == 403
                expected = {gateway}
                if mode == "managed":
                    expected.add(admin)
                    wait_port(admin, process, time.monotonic() + 5)
                    status, body = request(admin, {"X-VHTTPD-Admin-Token": "internal-test"},
                                           "/admin/workbench/instance")
                    assert status == 200 and json.loads(body)["ready"], body
                if mode == "tcp":
                    expected.add(api)
                    wait_port(api, process, time.monotonic() + 5)
                    assert request(api, {})[0] == 403
                if shutil.which("lsof"):
                    sockets = subprocess.check_output(
                        ["lsof", "-nP", "-a", "-p", str(process.pid), "-iTCP", "-sTCP:LISTEN", "-Fn"],
                        text=True,
                    )
                    ports = {int(row.rsplit(":", 1)[1]) for row in sockets.splitlines() if row.startswith("n")}
                    assert ports == expected, sockets
                print(mode, "OK")


if __name__ == "__main__":
    test_internal_listener()
