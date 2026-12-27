# HY2 for VJSX fetch

Build with `make build WITH_HY2=1`. The optional build stages the pinned
VJSX tree with the fetch selector patch. The default build needs no selector.
Use an isolated, trusted Workbench runtime per policy. The selector affects
the Node and script profiles of that process, not shell commands, direct
sockets or every vhttpd HTTP client.

Set these variables on the runtime service. Keep the password out of the
app directory, command line, logs and JavaScript environment.

```ini
VHTTPD_HY2_SERVER=relay.example.org:443
VHTTPD_HY2_SNI=relay.example.org
VHTTPD_HY2_PASSWORD_FILE=/run/secrets/hy2-password
VHTTPD_HY2_HOSTS=oauth2.googleapis.com,openidconnect.googleapis.com
VHTTPD_HY2_CA_FILE=/etc/ssl/certs/ca-certificates.crt
```

Use a regular password file readable only by the service account (0600).
Restart the runtime after rotating credentials. Omit the server to disable
routing. Hosts are exact matches. Selected hosts require HTTPS port 443.
Other hosts use normal fetch routing. Automatic native redirects are
disabled when a selector is installed. The VJSX host policy must allow
the destination and the temporary loopback proxy.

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

With the HY2 variables above exported on a trusted Linux test machine, run
the live test from the repository root.

```sh
v -cc clang -d use_openssl -path "$PWD/src|@vlib|@vmodules" run tests/hy2/google_probe.v
```

The QUIC clock is monotonic nanoseconds. Converting to milliseconds before
calling dial, poll or process_timeouts breaks retransmission under packet loss.
Only application deadlines and socket wait intervals use milliseconds here.
