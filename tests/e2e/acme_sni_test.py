"""Run the real vjsx ACME application with a local CA and two SNI names."""
import argparse
import base64
import datetime
import hashlib
import http.client
import http.server
import json
import os
import ssl
import subprocess
import tempfile
import threading
import time
from pathlib import Path

from acme_http01_test import DOMAIN, acme_instance_config, reserve_ports, running, verify_pending
from tls_reload_test import connect_tls, fingerprint, read_frame, read_headers, send_message, upgrade_websocket

SECOND = "second.example.test"


def dec(value):
    return base64.urlsafe_b64decode(value + "=" * (-len(value) % 4))


def certificate(port, hostname):
    with connect_tls(port, server_hostname=hostname) as connection:
        return fingerprint(connection)


def wait_certificate(port, hostname, previous=None):
    deadline = time.monotonic() + 40
    while time.monotonic() < deadline:
        try:
            current = certificate(port, hostname)
            if current != previous:
                return current
        except OSError:
            pass
        time.sleep(0.1)
    raise AssertionError(f"certificate not installed for {hostname}")


def verify(binary, folder, dns_fixture=None):
    ca, challenge, https, admin = reserve_ports(4)
    dns = dns_fixture(folder, ca, https) if dns_fixture else None
    if dns:
        conf, state = dns.config, dns.state
    else:
        conf, state = acme_instance_config(folder, challenge, https, admin, ca, sni_hosts=(DOMAIN, SECOND))
    release_first = threading.Event()
    release_second = threading.Event()
    challenged = set()
    certs = {}
    ca_cert, ca_key = folder/'ca.pem', folder/'ca.key'
    subprocess.run([
        "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
        "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost",
        "-addext", "basicConstraints=critical,CA:TRUE",
        "-addext", "keyUsage=critical,digitalSignature,keyEncipherment,keyCertSign,cRLSign",
        "-addext", "subjectKeyIdentifier=hash",
        "-keyout", ca_key, "-out", ca_cert,
    ], check=True, capture_output=True)
    (folder/'index').touch()
    (folder/'serial').write_text('01\n')
    ca_config = folder/'openssl.cnf'
    ca_config.write_text(f'''
[ca]
default_ca=local
[local]
database={folder/'index'}
new_certs_dir={folder}
certificate={ca_cert}
private_key={ca_key}
serial={folder/'serial'}
default_md=sha256
policy=policy
copy_extensions=copy
unique_subject=no
x509_extensions=server
[server]
basicConstraints=critical,CA:FALSE
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid:always
extendedKeyUsage=serverAuth
[policy]
commonName=optional
''')
    origin = f'https://localhost:{ca}'
    domains = {}
    authorizations = {}
    account = None

    class Authority(http.server.BaseHTTPRequestHandler):
        def send(self, body=None, status=200, headers=None):
            encoded = (body if isinstance(body, str) else json.dumps(body or {})).encode()
            self.send_response(status)
            self.send_header("Replay-Nonce", str(time.monotonic_ns()))
            for name, value in (headers or {}).items():
                self.send_header(name, value)
            self.send_header("Content-Length", str(len(encoded) if self.command != "HEAD" else 0))
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(encoded)

        def do_HEAD(self):
            self.send()

        def do_GET(self):
            if dns and self.path.startswith("/resolve?"):
                return dns.resolve(self)
            if not release_first.wait(timeout=10):
                self.send(status=503)
                return
            self.send({
                "newNonce": origin + "/nonce",
                "newAccount": origin + "/account",
                "newOrder": origin + "/order",
            })

        def do_POST(self):
            nonlocal account
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            if dns and self.path == "/update":
                return dns.update(self, body)
            protected = json.loads(dec(body["protected"]))
            assert protected["alg"] == "ES256" and protected["nonce"]
            assert protected["url"] == origin + self.path
            assert len(dec(body["signature"])) == 64
            payload = json.loads(dec(body["payload"])) if body["payload"] else None
            if self.path == "/account":
                assert payload["termsOfServiceAgreed"] and account is None
                account = protected["jwk"]
                self.send(status=201, headers={"Location": origin + "/acct/1"})
                return
            assert protected["kid"] == origin + "/acct/1"
            if self.path == "/order":
                identifiers = payload["identifiers"]
                assert all(item["type"] == "dns" for item in identifiers)
                names = tuple(item["value"] for item in identifiers)
                if dns:
                    assert names == dns.names
                else:
                    assert names in ((DOMAIN,), (SECOND,))
                if names == (SECOND,) and not release_second.wait(timeout=10):
                    self.send(status=503)
                    return
                number = len(domains) + 1
                domains[number] = names
                auth_urls = []
                for name in reversed(names):
                    auth_id = len(authorizations) + 1
                    authorizations[auth_id] = name
                    auth_urls.append(f"{origin}/auth/{auth_id}")
                    # A CA may reuse an unexpired apex authorization at renewal.
                    if dns and number > 1 and not name.startswith("*."):
                        challenged.add(auth_id)
                self.send({"authorizations": auth_urls},
                          201, {"Location": f"{origin}/order/{number}"})
                return

            _, kind, order = self.path.split("/")
            number = int(order)
            if kind == "auth":
                self.send({
                    "identifier": {"type": "dns", "value": authorizations[number].removeprefix("*.")},
                    "wildcard": authorizations[number].startswith("*."),
                    "status": "valid" if number in challenged else "pending",
                    "challenges": [{
                        "type": "dns-01" if dns else "http-01",
                        "token": f"token{number}",
                        "url": f"{origin}/challenge/{number}",
                    }],
                })
            elif kind == "challenge":
                if dns:
                    dns.validate(number, account)
                    challenged.add(number)
                    self.send()
                else:
                    self.check_challenge(number, account)
            elif kind == "order":
                if number in certs:
                    self.send({"status": "valid", "certificate": f"{origin}/cert/{number}"})
                else:
                    self.send({"status": "ready", "finalize": f"{origin}/finalize/{number}"})
            elif kind == "finalize":
                assert set(authorizations) == challenged
                self.issue(number, payload["csr"])
            elif kind == "cert":
                self.send(certs[number])
            else:
                self.send(status=404)

        def check_challenge(self, number, account_key):
            connection = http.client.HTTPConnection("127.0.0.1", challenge, timeout=3)
            try:
                connection.request("GET", f"/.well-known/acme-challenge/token{number}",
                                   headers={"Host": authorizations[number]})
                reply = connection.getresponse()
                public_jwk = json.dumps(account_key, sort_keys=True, separators=(",", ":")).encode()
                thumbprint = base64.urlsafe_b64encode(hashlib.sha256(public_jwk).digest()).rstrip(b"=")
                assert (reply.status, reply.read()) == (200, f"token{number}.".encode() + thumbprint)
            finally:
                connection.close()
            challenged.add(number)
            self.send()

        def issue(self, number, encoded_csr):
            csr = folder / "request.der"
            pem = folder / "request.pem"
            out = folder / "issued.pem"
            csr.write_bytes(dec(encoded_csr))
            subprocess.run(["openssl", "req", "-verify", "-inform", "DER", "-in", csr, "-out", pem],
                           check=True, capture_output=True)
            now = datetime.datetime.now(datetime.timezone.utc)
            # Renewed leaves must outlive the other host’s first renewal and restart.
            renewed = any(domains[i] == domains[number] for i in certs)
            lifetime = 90 if renewed else (13 if dns else 16 if domains[number] == (DOMAIN,) else 26)

            def date(seconds):
                return (now + datetime.timedelta(seconds=seconds)).strftime("%y%m%d%H%M%SZ")

            subprocess.run([
                "openssl", "ca", "-batch", "-notext", "-config", ca_config,
                "-in", pem, "-out", out, "-startdate", date(-1), "-enddate", date(lifetime),
            ], check=True, capture_output=True)
            certs[number] = out.read_text()
            self.send({"status": "valid"})

    server = http.server.ThreadingHTTPServer(("127.0.0.1", ca), Authority)
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(ca_cert, ca_key)
    server.socket = tls.wrap_socket(server.socket, server_side=True)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    command = [binary, "--config", conf]
    env = dict(os.environ, SSL_CERT_FILE=str(ca_cert))
    try:
        if dns:
            release_first.set()
            return dns.verify(command, folder, env, https, domains, certs)
        with running(command, folder, "app.log", env) as process:
            verify_pending(process, challenge, https, admin)
            release_first.set()
            first_a = wait_certificate(https, DOMAIN)
            try:
                certificate(https, SECOND)
            except ssl.SSLError:
                pass
            else:
                raise AssertionError("an unissued SNI name received another domain's certificate")
            release_second.set()
            first_b = wait_certificate(https, SECOND)
            assert first_a != first_b
            with (connect_tls(https, server_hostname=DOMAIN) as ws, ws.makefile("rb") as frames,
                  connect_tls(https, server_hostname=SECOND) as sse, sse.makefile("rb") as events):
                upgrade_websocket(ws, frames)
                assert read_frame(frames, 1) == b"echo:connected"
                sse.sendall(f"GET /events/sse HTTP/1.1\r\nHost: {SECOND}\r\n\r\n".encode())
                status, _ = read_headers(events)
                assert status.startswith(b"HTTP/1.1 200 ")
                assert [events.readline() for _ in range(4)] == [
                    b"event: tick\n", b"data: before\n", b"data: multiline\n", b"\n",
                ]
                second_a = wait_certificate(https, DOMAIN, first_a)
                assert certificate(https, SECOND) == first_b
                second_b = wait_certificate(https, SECOND, first_b)
                assert certificate(https, DOMAIN) == second_a
                assert fingerprint(ws) == first_a and fingerprint(sse) == first_b
                send_message(ws, b"renewed")
                assert read_frame(frames, 1) == b"echo:renewed"
                (folder / "release-sse").touch()
                assert [events.readline() for _ in range(3)] == [
                    b"event: tick\n", b"data: after\n", b"\n",
                ]
            assert set(challenged) == set(certs)
            assert list(domains.values()).count((DOMAIN,)) == list(domains.values()).count((SECOND,)) == 2
        with running(command, folder, "restart.log", env):
            assert wait_certificate(https, DOMAIN) == second_a
            assert wait_certificate(https, SECOND) == second_b
            assert len(domains) == 4
    finally:
        release_first.set()
        release_second.set()
        server.shutdown()
        server.server_close()
    assert {path.name for path in state.glob("*.pem")} == {f"{DOMAIN}.pem", f"{SECOND}.pem"}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("vhttpd", type=Path)
    binary = parser.parse_args().vhttpd.resolve()
    with tempfile.TemporaryDirectory(prefix="acme-sni-", dir="/tmp") as root:
        verify(binary, Path(root))
    print("ACME SNI passed: first domain independently available, two issuances and renewals, restart reuse")


if __name__ == "__main__":
    main()
