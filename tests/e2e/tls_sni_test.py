"""Verify SNI selection and atomic certificate reload on one HTTPS port."""

import argparse
import tempfile
import time
from pathlib import Path

from acme_http01_test import reserve_ports, running, wait_port
from tls_reload_test import (
    ADMIN_TOKEN, connect_tls, create_certificates, fingerprint, reload_certificates,
)

DOMAIN_A = "a.example.test"
DOMAIN_B = "b.example.test"


def config_text(directory, https, admin):
    return f"""
version = 2
[server]
pid_file = "{directory / 'instance.pid'}"
[listeners.https]
host = "127.0.0.1"
port = {https}
protocol = "http"
transport = "tcp"
[[listeners.https.tls.certificates]]
hosts = ["{DOMAIN_A}"]
cert = "a.pem"
cert_key = "a.key"
[[listeners.https.tls.certificates]]
hosts = ["{DOMAIN_B}"]
cert = "b.pem"
cert_key = "b.key"
[[listeners.https.tls.certificates]]
hosts = ["*.example.test"]
cert = "b.pem"
cert_key = "b.key"
[listeners.admin]
host = "127.0.0.1"
port = {admin}
protocol = "http"
transport = "tcp"
[control]
listener = "listener:admin"
token = "{ADMIN_TOKEN}"
[engines.site]
kind = "vjsx"
entry = "site.mts"
[adapters.site]
kind = "http-handler"
engine = "engine:site"
[[pipelines]]
id = "a"
ingress = "listener:https"
match.paths = ["*"]
match.hosts = ["{DOMAIN_A}"]
egress = "adapter:site"
[[pipelines]]
id = "b"
ingress = "listener:https"
match.paths = ["*"]
match.hosts = ["{DOMAIN_B}"]
egress = "adapter:site"
"""


def fetch(https, hostname, expected_certificate, expected_body):
    with connect_tls(https, server_hostname=hostname) as connection:
        assert fingerprint(connection) == expected_certificate
        connection.sendall(
            f"GET / HTTP/1.1\r\nHost: {hostname.lower()}\r\nConnection: close\r\n\r\n".encode()
        )
        with connection.makefile("rb") as response:
            data = response.read()
        assert data.startswith(b"HTTP/1.1 200 ") and data.endswith(expected_body), data


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("vhttpd", type=Path)
    binary = parser.parse_args().vhttpd.resolve()
    with tempfile.TemporaryDirectory(prefix="vhttpd-sni-", dir="/tmp") as root:
        directory = Path(root)
        replacement = directory / "replacement"
        replacement.mkdir()
        previous = create_certificates(directory)
        candidate = create_certificates(replacement)["b"]
        https, admin = reserve_ports(2)
        (directory / "site.mts").write_text("""
export function http(ctx) {
  return ctx.text(ctx.host, 200);
}
""")
        config = directory / "vhttpd.toml"
        config.write_text(config_text(directory, https, admin))
        with running([binary, "--config", config], directory, "vhttpd.log") as process:
            wait_port(https, process, time.monotonic() + 10)
            wait_port(admin, process, time.monotonic() + 10)
            fetch(https, DOMAIN_A, previous["a"], DOMAIN_A.encode())
            fetch(https, DOMAIN_B.upper(), previous["b"], DOMAIN_B.encode())
            # Exact a.example.test above must beat the later wildcard.
            with connect_tls(https, server_hostname="other.example.test") as wildcard:
                assert fingerprint(wildcard) == previous["b"]
            with connect_tls(https, server_hostname="two.other.example.test") as fallback:
                assert fingerprint(fallback) == previous["a"]
            with connect_tls(https, server_hostname=None) as default:
                assert fingerprint(default) == previous["a"]
            with connect_tls(https, server_hostname=DOMAIN_B) as established:
                (replacement / "b.pem").replace(directory / "b.pem")
                assert reload_certificates(admin)[0] == 422
                fetch(https, DOMAIN_A, previous["a"], DOMAIN_A.encode())
                fetch(https, DOMAIN_B, previous["b"], DOMAIN_B.encode())
                (replacement / "b.key").replace(directory / "b.key")
                assert reload_certificates(admin)[0] == 200
                fetch(https, DOMAIN_A, previous["a"], DOMAIN_A.encode())
                fetch(https, DOMAIN_B, candidate, DOMAIN_B.encode())
                assert fingerprint(established) == previous["b"]
                established.sendall(
                    f"GET / HTTP/1.1\r\nHost: {DOMAIN_B}\r\nConnection: close\r\n\r\n".encode()
                )
                with established.makefile("rb") as response:
                    assert response.read().endswith(DOMAIN_B.encode())
    print("SNI passed: two hostnames on one port, default certificate, atomic reload, existing TLS connection")


if __name__ == "__main__":
    main()
