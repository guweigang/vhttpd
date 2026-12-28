# HY2 for VJSX fetch

For application-specific routing and encrypted profiles, see [Workbench network egress](workbench-egress.md).

Build with `make build WITH_HY2=1 WITH_VAULT=1` for Workbench-managed HY2.
The pinned VJSX tree provides the fetch selector. The default CA bundle is
`/etc/ssl/cert.pem` on macOS and `/etc/ssl/certs/ca-certificates.crt` on Linux.
Use an isolated, trusted Workbench runtime per policy. The selector affects
the Node and script profiles of that process, not shell commands, direct
sockets or every vhttpd HTTP client.

Use [ordered egress rules](egress-router.md). Configure the server, SNI and password in Workbench. Live policy changes and credential rotation take effect on new requests after the next refresh. HY2 requires HTTPS on port 443. VHTTPD_HY2_CA_FILE can override the CA bundle.

The VJSX host policy must allow the destination and the temporary loopback proxy. Native automatic redirects are disabled when a selector is installed.

The V client uses net.quic and HTTP/3 authentication. Each HTTP CONNECT
listener is single-use, loopback-only, capability protected and bound to a
fixed destination. The existing HTTP client negotiates TLS with the original
destination inside the tunnel. Each idle QUIC connection is eligible for
exclusive reuse for eight seconds and up to eight streams in sequence.
Overlapping requests can open separate connections. The relay retries
setup timeouts once before handing off CONNECT. It never replays application
data. The tunnel deadline is 25 seconds, suitable for small OAuth requests.

This subset supports password authentication and TCP forwarding.
UDP forwarding, obfuscation and port hopping are outside this implementation.
See the [protocol](https://v2.hysteria.network/docs/developers/Protocol/)
and [Go client](https://github.com/apernet/hysteria/tree/master/core/client).

Run `v -cc clang test src/hy2` with loopback binding enabled. A live smoke
test should use empty POST /token and unauthenticated GET /v1/userinfo.
Expect HTTP 400 and 401 respectively. Those tests do not establish that a
user consent flow succeeded.

Only the standalone diagnostic below uses VHTTPD_HY2_SERVER, VHTTPD_HY2_SNI and VHTTPD_HY2_PASSWORD_FILE. Use a private regular file (0600) on a trusted test machine.

```sh
v -cc clang -d use_openssl -path "$PWD/src|@vlib|@vmodules" run tests/hy2/google_probe.v
```

The QUIC clock is monotonic nanoseconds. Converting to milliseconds before
calling dial, poll or process_timeouts breaks retransmission under packet loss.
Only application deadlines and socket wait intervals use milliseconds here.
