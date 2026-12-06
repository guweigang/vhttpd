"""Run built-in ACME against Pebble with actual HTTP-01 and short-lived certificates."""

import argparse
import contextlib
import http.client
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import time

from tls_reload_test import (
    ADMIN_TOKEN, APP, REPO, connect_tls, fingerprint, fresh_fingerprint, read_frame,
    read_headers, send_message, upgrade_websocket,
)

DOMAIN = "acme-probe.example.test"


@contextlib.contextmanager
def running(command, directory, log_name, env=None):
    log_path = directory / log_name
    with log_path.open("w") as log:
        process = subprocess.Popen(command, cwd=directory, env=env, stdout=log, stderr=log)
        try:
            yield process
        except Exception:
            print(log_path.read_text(), flush=True)
            raise
        finally:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=5)


def reserve_ports(count):
    with contextlib.ExitStack() as stack:
        sockets = [stack.enter_context(socket.socket()) for _ in range(count)]
        for sock in sockets:
            sock.bind(("127.0.0.1", 0))
        return [sock.getsockname()[1] for sock in sockets]


def wait_port(port, process, deadline):
    while time.monotonic() < deadline and process.poll() is None:
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=1):
                return
        except OSError:
            time.sleep(0.05)
    raise AssertionError(f"service did not start on port {port}: {process.poll()}")


def pebble_config(directory, acme_port, management_port, challenge_port):
    pem = directory / "pebble.pem"
    key = directory / "pebble.key"
    subprocess.run(
        ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
         "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost,IP:127.0.0.1",
         "-keyout", key, "-out", pem], check=True, capture_output=True,
    )
    config = directory / "pebble.json"
    config.write_text(json.dumps({"pebble": {
        "listenAddress": f"127.0.0.1:{acme_port}",
        "managementListenAddress": f"127.0.0.1:{management_port}",
        "certificate": str(pem), "privateKey": str(key),
        "httpPort": challenge_port, "tlsPort": challenge_port,
        "retryAfter": {"authz": 1, "order": 1},
        "keyAlgorithm": "ecdsa",
        "profiles": {"default": {"description": "Short integration-test lifetime", "validityPeriod": 18}},
    }}))
    return config, pem


def acme_instance_config(directory, challenge, https, admin, ca, *, scheme="https", sni_hosts=()):
    state = directory / "acme-state"
    state.mkdir(mode=0o700)
    (directory / "websocket-echo.php").symlink_to(REPO / "examples/websocket_echo_app.php")
    (directory / "combined.php").write_text(APP.replace("microtime(true) + 10", "microtime(true) + 40"))
    (directory / "unprivileged.mts").write_text("""
export function http(ctx) {
  try { ctx.runtime.tls.activate("https"); }
  catch (error) { return ctx.text(String(error), 403); }
  return ctx.text("unexpected TLS access", 500);
}
""")
    config = directory / "vhttpd.toml"
    worker = REPO / "php/package/bin/vphp-worker"
    tls_files = f'cert = "{state / "tls.pem"}"\ncert_key = "{state / "tls.pem"}"'
    if sni_hosts:
        tls_files = "\n".join(
            f'[[listeners.https.tls.certificates]]\nhosts = [{json.dumps(host)}]\n'
            f'cert = {json.dumps(str(state / (host + ".pem")))}\n'
            f'cert_key = {json.dumps(str(state / (host + ".pem")))}'
            for host in sni_hosts
        )
    config.write_text(f"""
version = 2
[server]
pid_file = "{directory / 'instance.pid'}"
[observability]
event_log = "{directory / 'events.ndjson'}"
[listeners.http]
protocol = "http"
transport = "tcp"
host = "127.0.0.1"
port = {challenge}
[listeners.https]
protocol = "http"
transport = "tcp"
host = "127.0.0.1"
port = {https}
[listeners.https.tls]
activation = "when_certificate_ready"
managed_by = "acme"
{tls_files}
[listeners.admin]
protocol = "http"
transport = "tcp"
host = "127.0.0.1"
port = {admin}
[control]
listener = "listener:admin"
token = "{ADMIN_TOKEN}"
[engines.acme]
kind = "vjsx"
entry = "builtin:acme"
module_root = "{directory}"
[engines.acme.options]
domain = "{DOMAIN}"
directory = "{scheme}://localhost:{ca}/dir"
state_dir = "acme-state"
listener = "https"
http_origin = "http://127.0.0.1:{challenge}"
interval_seconds = "1"
renew_before_seconds = "5"
[engines.php]
kind = "php-worker"
entry = "{worker}"
app = "{directory / 'combined.php'}"
socket = "{directory / 'worker.sock'}"
autostart = true
pool_size = 2
read_timeout_ms = 8000
stream_dispatch = true
websocket_dispatch = true
[engines.unprivileged]
kind = "vjsx"
entry = "{directory / 'unprivileged.mts'}"
[adapters.unprivileged]
kind = "http-handler"
engine = "engine:unprivileged"
[adapters.acme]
kind = "http-handler"
engine = "engine:acme"
[adapters.php]
kind = "http-handler"
engine = "engine:php"
[[pipelines]]
id = "http-01"
ingress = "listener:http"
match.paths = ["/.well-known/acme-challenge/*"]
egress = "adapter:acme"
[[pipelines]]
id = "unprivileged"
ingress = "listener:http"
match.paths = ["/test-tls-authorization"]
egress = "adapter:unprivileged"
[[pipelines]]
id = "https-site"
ingress = "listener:https"
match.paths = ["*"]
egress = "adapter:php"
""")
    return config, state


def verify_pending(process, challenge, https, admin):
    wait_port(challenge, process, time.monotonic() + 15)
    wait_port(admin, process, time.monotonic() + 15)
    connection = http.client.HTTPConnection("127.0.0.1", challenge, timeout=5)
    try:
        connection.request("GET", "/test-tls-authorization")
        response = connection.getresponse()
        assert response.status == 403 and b"tls_activation_forbidden" in response.read()
    finally:
        connection.close()
    with socket.socket() as peer:
        assert peer.connect_ex(("127.0.0.1", https)) != 0


def verify_live_renewal(process, state, port, challenge_port, directory):
    wait_port(port, process, time.monotonic() + 45)
    first = fresh_fingerprint(port)
    with (connect_tls(port) as ws, ws.makefile("rb") as frames,
          connect_tls(port) as sse, sse.makefile("rb") as events):
        assert fingerprint(ws) == fingerprint(sse) == first
        upgrade_websocket(ws, frames)
        assert read_frame(frames, 1) == b"echo:connected"
        sse.sendall(b"GET /events/sse HTTP/1.1\r\nHost: localhost\r\n\r\n")
        status, _ = read_headers(events)
        assert status.startswith(b"HTTP/1.1 200 "), status
        assert [events.readline() for _ in range(4)] == [
            b"event: tick\n", b"data: before\n", b"data: multiline\n", b"\n",
        ]
        deadline = time.monotonic() + 35
        second = first
        while time.monotonic() < deadline:
            second = fresh_fingerprint(port)
            if second != first:
                break
            time.sleep(0.15)
        assert second != first, "timed renewal never switched the listener"
        assert [fresh_fingerprint(port) for _ in range(5)] == [second] * 5
        (directory / "release-sse").touch()
        assert [events.readline() for _ in range(3)] == [
            b"event: tick\n", b"data: after\n", b"\n",
        ]
        send_message(ws, b"renewed")
        assert read_frame(frames, 1) == b"echo:renewed"
        assert fingerprint(ws) == fingerprint(sse) == first
        assert process.poll() is None
    with socket.create_connection(("127.0.0.1", challenge_port), timeout=2) as challenge:
        challenge.sendall(f"GET /.well-known/acme-challenge/unknown HTTP/1.1\r\nHost: {DOMAIN}\r\n\r\n".encode())
        assert challenge.recv(80).startswith(b"HTTP/1.1 404 ")
    stored = json.loads((state / "account.json").read_text())
    assert stored["kid"] and stored["directory"].startswith("https://localhost:")
    assert (state.stat().st_mode & 0o077) == 0
    assert (state / "tls.pem").is_file()
    return second


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("vhttpd", type=Path)
    parser.add_argument("pebble", type=Path)
    parser.add_argument("challtestsrv", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="va-", dir="/tmp") as root:
        directory = Path(root)
        dns, dns_control, ca, ca_control, challenge, https, admin = reserve_ports(7)
        config, ca_pem = pebble_config(directory, ca, ca_control, challenge)
        instance_config, state = acme_instance_config(directory, challenge, https, admin, ca)
        dns_cmd = [args.challtestsrv.resolve(), "-dnsserver", f"127.0.0.1:{dns}",
                   "-management", f"127.0.0.1:{dns_control}", "-defaultIPv6", "",
                   "-http01", "", "-https01", "", "-tlsalpn01", "", "-doh", ""]
        pebble_cmd = [args.pebble.resolve(), "-config", config, "-dnsserver", f"127.0.0.1:{dns}"]
        env = dict(os.environ, PEBBLE_VA_NOSLEEP="1", PEBBLE_AUTHZREUSE="0", PEBBLE_WFE_NONCEREJECT="0")
        env.pop("PEBBLE_VA_ALWAYS_VALID", None)
        command = [args.vhttpd.resolve(), "--config", instance_config]
        vhttpd_env = dict(os.environ, SSL_CERT_FILE=str(ca_pem))
        with running(dns_cmd, directory, "dns.log") as dns_process:
            wait_port(dns_control, dns_process, time.monotonic() + 5)
            with contextlib.ExitStack() as services:
                with running(command, directory, "vhttpd.log", vhttpd_env) as vhttpd:
                    verify_pending(vhttpd, challenge, https, admin)
                    pebble = services.enter_context(running(pebble_cmd, directory, "pebble.log", env))
                    wait_port(ca, pebble, time.monotonic() + 5)
                    renewed = verify_live_renewal(vhttpd, state, https, challenge, directory)
                installed_at = (state / "tls.pem").stat().st_mtime_ns
                with running(command, directory, "restart.log", vhttpd_env) as restarted:
                    wait_port(https, restarted, time.monotonic() + 10)
                    assert fresh_fingerprint(https) == renewed
                assert (state / "tls.pem").stat().st_mtime_ns == installed_at
    print("Pebble HTTP-01 passed: first issuance, scheduled renewal, hot replacement, restart reuse, WSS and SSE survived")


if __name__ == "__main__":
    main()
