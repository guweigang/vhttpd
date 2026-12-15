"""Exercise wildcard DNS-01 with loopback ACME, acme-dns and DNS-over-HTTPS."""
import argparse
import base64
import hashlib
import json
from pathlib import Path
import ssl
import socket
import tomllib
import tempfile
import time
from urllib.parse import parse_qs, urlsplit

from acme_http01_test import running
from tls_reload_test import connect_tls, fingerprint

ZONE = "example.test"
WILDCARD = "*." + ZONE
OWNER = "_acme-challenge." + ZONE


class DNSFixture:
    names = (ZONE, WILDCARD)

    def __init__(self, folder, ca, https):
        self.values = []
        self.queries = []
        self.state = folder / "acme-state"
        self.state.mkdir(mode=0o700)
        creds = folder / "dns.json"
        creds.write_text(json.dumps(dict(zone=ZONE, endpoint=f"https://localhost:{ca}",
                                         username="local-user", password="local-password", subdomain="alias")))
        creds.chmod(0o600)
        (folder / "site.mts").write_text('export function http(ctx) { return ctx.text("wildcard", 200); }')
        self.config = folder / "dns.toml"
        example = Path(__file__).resolve().parents[2] / "examples/config/acme-dns01-v2.toml"
        config = (example.read_text()
                  .replace("example.com", ZONE)
                  .replace('host = "0.0.0.0"', 'host = "127.0.0.1"')
                  .replace("port = 443", f"port = {https}")
                  .replace("https://acme-staging-v02.api.letsencrypt.org/directory", f"https://localhost:{ca}/dir")
                  .replace("https://cloudflare-dns.com/dns-query", f"https://localhost:{ca}/resolve")
                  .replace('dns_provider = "cloudflare"', 'dns_provider = "acme-dns"')
                  .replace("./secrets/cloudflare.json", "dns.json")
                  .replace("../vjsx/hello-handler.mts", "./site.mts")
                  .replace('dns_propagation_timeout_seconds = "120"',
                           'dns_propagation_timeout_seconds = "10"\ninterval_seconds = "1"\nrenew_before_seconds = "5"'))
        if self.names == (WILDCARD,):
            config = config.replace(f'hosts = ["{ZONE}", "{WILDCARD}"]', f'hosts = ["{WILDCARD}"]')
        parsed = tomllib.loads(config)
        options = parsed["engines"]["acme"]["options"]
        assert options["directory"] == f"https://localhost:{ca}/dir"
        assert options["dns_resolver_url"] == f"https://localhost:{ca}/resolve"
        assert parsed["listeners"]["https"]["host"] == "127.0.0.1"
        self.config.write_text(config)

    def update(self, req, body):
        assert req.headers["X-Api-User"] == "local-user"
        assert req.headers["X-Api-Key"] == "local-password"
        assert body["subdomain"] == "alias" and len(body["txt"]) == 43
        self.values.append(body["txt"])
        self.queries.append(0)
        req.send({"txt": body["txt"]})

    def resolve(self, req):
        assert parse_qs(urlsplit(req.path).query) == {"name": [OWNER], "type": ["TXT"]}
        assert req.headers["Accept"] == "application/dns-json"
        self.queries[-1] += 1
        answers = [dict(name=OWNER + ".", type=5, data="alias.dns.test."),
                   dict(name="alias.dns.test.", type=16, data='"unrelated"')]
        if self.queries[-1] > 1:
            answers.append(dict(name="alias.dns.test.", type=16, data=json.dumps(self.values[-1])))
        req.send({"Status": 0, "Answer": answers})

    def validate(self, number, jwk):
        def digest(data):
            return base64.urlsafe_b64encode(hashlib.sha256(data).digest()).rstrip(b"=")
        thumbprint = digest(json.dumps(jwk, sort_keys=True, separators=(",", ":")).encode())
        assert self.queries[-1] >= 2
        assert self.values[-1] == digest(f"token{number}.".encode() + thumbprint).decode()

    def verify(self, command, folder, env, https, domains, certs):
        from acme_sni_test import certificate, wait_certificate
        with running(command, folder, "dns.log", env) as process:
            first = wait_certificate(https, "one.example.test")
            assert certificate(https, "TWO.example.test") == first
            rejected = ["deep.one.example.test", "other.test"]
            if ZONE in self.names:
                assert certificate(https, ZONE) == first
            else:
                rejected.append(ZONE)
            for host in rejected:
                try:
                    certificate(https, host)
                except ssl.SSLError:
                    continue
                raise AssertionError("unexpected SNI match: " + host)
            with connect_tls(https, server_hostname="one.example.test") as existing:
                second = wait_certificate(https, "one.example.test", first)
                assert fingerprint(existing) == first
                assert certificate(https, "two.example.test") == second
            assert process.poll() is None and len(certs) == 2
            assert list(domains.values()) == [self.names, self.names]
            assert len(set(self.values)) == len(self.values) == len(self.names) + 1
            assert list(self.state.glob("*.pem")) == [self.state / "wildcard.pem"]
            trust = ssl.create_default_context(cafile=str(folder / "ca.pem"))
            for host in ([ZONE] if ZONE in self.names else []) + ["one.example.test"]:
                with socket.create_connection(("127.0.0.1", https), timeout=4) as raw:
                    with trust.wrap_socket(raw, server_hostname=host) as peer:
                        assert set(peer.getpeercert()["subjectAltName"]) == {("DNS", n) for n in self.names}
                        assert fingerprint(peer) == second
        with running(command, folder, "restart.log", env):
            assert wait_certificate(https, "one.example.test") == second
            if ZONE in self.names:
                assert certificate(https, ZONE) == second
            time.sleep(1.5)
            assert len(domains) == 2 and len(self.values) == len(self.names) + 1


class WildcardOnly(DNSFixture):
    names = (WILDCARD,)


if __name__ == "__main__":
    from acme_sni_test import verify
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("vhttpd", type=Path)
    parser.add_argument("--wildcard-only", action="store_true")
    args = parser.parse_args()
    fixture = WildcardOnly if args.wildcard_only else DNSFixture
    with tempfile.TemporaryDirectory(prefix="acme-dns-", dir="/tmp") as root:
        verify(args.vhttpd.resolve(), Path(root), dns_fixture=fixture)
    print("PASS DNS-01 issuance, delayed TXT propagation, renewal, live TLS and restart", fixture.names)
