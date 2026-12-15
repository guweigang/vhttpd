# Headscale behind the native proxy executor

[The example](vhttpd.toml) listens on loopback TCP 18443 and forwards to Headscale
on HTTP port 18080. It uses the v2 HTTP pipeline and runs without a PHP worker or
JavaScript entry point.

```sh
./vhttpd --config examples/headscale/vhttpd.toml
curl --noproxy '*' 'http://127.0.0.1:18443/key?v=106'
```

For a public deployment, set the listener address and port, enable the commented
TLS table with a valid certificate and key, and set Headscale's `server_url` to
the public HTTPS origin. Keep the Headscale listener private. When sharing a
listener, add `match.hosts = ["vpn.example.com"]` to the pipeline and place it
before a catch-all rule. Configure Headscale to trust only the immediate proxy
for forwarded headers. For embedded DERP, expose STUN separately on UDP 3478.
See the [Headscale reverse proxy guide](https://headscale.net/stable/ref/integration/reverse-proxy/).

## Using the executor with other applications

Use a v2 engine with `kind = "proxy"`, reference it from an `http-handler` adapter
and select that adapter in a pipeline. The pipeline controls host and path
matching, rewrites and request policies. Explicit proxy routes also take
precedence over the built-in health, dispatch and example event handlers.

| Engine option | Behavior |
| --- | --- |
| `upstream` | Required HTTP or HTTPS origin. Use a pipeline rewrite for a path prefix. |
| `preserve_host` | Defaults to false. Set true to send the original Host to the upstream. |
| `upgrade` | Defaults to an empty list. Each entry enables one case-insensitive protocol token for an HTTP upstream. |
| `read_timeout_ms` | Upstream HTTP read timeout in milliseconds. The default is 30000. Allow more time than the longest gap between heartbeats. |

Ordinary HTTP uses V's [net.http.ReverseProxy](https://github.com/vlang/v/blob/cb0b6218d1/vlib/net/http/reverse_proxy.v)
and HTTP connection pool. vhttpd rebuilds the forwarding headers, passes
redirects to the client and preserves multiple Set-Cookie fields. Response
headers are limited to 64 KiB. Upstream failures before streaming return 502.

**File downloads** stream automatically for successful responses with a body
when the length exceeds 1 MiB or is unknown. Attachments and 206 Partial
Content responses stream even when smaller. The proxy sends the first bytes
as they arrive and waits for downstream writes before reading further. There
is no cumulative 64 MiB limit on streamed downloads. The proxy preserves
Content-Length for fixed-length files and uses HTTP/1.1 chunked transfer
for unknown lengths. If the upstream disconnects prematurely, the proxy
closes the downstream connection without signaling successful completion.

Range requests bypass the response cache. Resuming a download requires the
origin to honor Range. For example, to resume a local file named `data.bin`:

```sh
curl -C - -o data.bin http://127.0.0.1:18443/data.bin
```

Small fixed-length responses remain eligible for caching. Streamed responses
skip cache storage. The 64 MiB receive limit still protects buffered paths,
including error responses.

**File uploads** stream automatically on proxy pipelines without transforms.
POST, PUT and PATCH use this path for bodies over 1 MiB, chunked requests
and requests with a positive length and `Expect: 100-continue`. Smaller
fixed-length requests without Expect retain normal veb buffering. Upgrade,
non-proxy routes and pipelines with transforms keep their existing handling.

The proxy forwards the bytes already read with the headers, then reuses a
32 KiB buffer. Each write to the upstream finishes before the next read.
Multipart boundaries and binary data pass through unchanged. Chunk extensions
and trailers are discarded. The proxy handles 100 Continue locally after
connecting upstream. It closes both connections after the exchange and
never retries a streamed body. A slow upload occupies a request worker.
The proxy waits up to 30 seconds for the next client read and reads the
upstream response after forwarding the body.

Streamed uploads bypass the normal 64 MiB body buffer limit. To cap uploads,
define a limit and attach it to the relevant pipeline with
`policies = ["policy:limits/upload"]`.

```toml
[policies.limits.upload]
max_body_bytes = 536870912
```

A declared length above the limit returns 413 before upstream dispatch.
For chunked uploads the proxy checks each chunk against the remaining budget.
If the limit is exceeded, the upstream may already have received a prefix.
The origin should discard incomplete uploads.

Use `make build` or `make prod` with the pinned V revision. The build stages
private copies of fasthttp, veb and net.http under `tmp/v-upload` to support
incremental request bodies. The installed V library stays unchanged.
Windows builds retain buffered uploads.

**Server-sent events** stream automatically when the upstream returns HTTP
200 with `Content-Type: text/event-stream`, including charset parameters.
GET and POST both work without an Upgrade token or a separate adapter.
The proxy forwards each body fragment as it arrives, including comments,
event IDs, retry fields and multi-line data. It does not interpret `[DONE]`.
The 64 MiB aggregate limit does not apply to SSE. The upstream must flush
its output. Send periodic comments to keep quiet streams alive. A broken
upstream after headers have been sent terminates the stream without a final
HTTP chunk. Reconnection and replay using `Last-Event-ID` belong to the
client and the origin.

For example, point the adapter at this engine and run
`curl -N -H 'Accept: text/event-stream' http://127.0.0.1:18443/events`
with an SSE origin serving `/events` on port 9000.

```toml
[engines.events]
kind = "proxy"
upstream = "http://127.0.0.1:9000"
read_timeout_ms = 90000
```

Upgrade accepts HTTP/1.1 requests including POST. The client must send
`Connection: Upgrade` and a single allowed protocol. The upstream must confirm
the same protocol in a 101 response within 10 seconds and 64 KiB of headers.
A disallowed upgrade returns 400. A failed upstream handshake returns 502.
After the handshake, both directions carry opaque bytes. Either endpoint
closing or server shutdown stops the tunnel. Client-facing TLS is supported.
Use a private HTTP origin for upgrades. There is no UDP forwarding.

## Verification

```sh
make test src/executor/proxy_test.v
python3 tests/e2e/proxy_test.py
# Optional 2049 MiB per upload and 1 GiB per download, fixed-length and chunked
VHTTPD_UPLOAD_MIB=2049 VHTTPD_DOWNLOAD_MIB=1024 python3 tests/e2e/proxy_test.py
bash tests/e2e/headscale_proxy_test.sh
```

Set `VHTTPD_BIN` for either end-to-end test to use a different build.
The generic test runs in `make test-e2e`. Set `VHTTPD_E2E_HEADSCALE=1` to
include the container test. It needs Docker with loopback access through
`host.docker.internal` (tested with OrbStack), OpenSSL with `-addext`, curl,
Python 3 and free TCP ports 18080 and 18443.

The container test creates a temporary TLS certificate and starts Headscale
0.26.1 with embedded DERP plus two ephemeral userspace Tailscale 1.82.5
clients. Both client containers need `NET_ADMIN` to block outbound peer UDP
inside their own network namespaces. The host firewall and host Tailscale
configuration stay untouched. Use a Docker network where both containers
can initially communicate directly over UDP.

1. Verify the public key endpoint and the first DERP server key frame.
   Register both nodes, check distinct addresses, confirm direct pings in
   both directions and exchange random TCP data.
2. Block outbound UDP except DNS in both clients. Allow time for the direct
   path to expire. Require both pings to report the private DERP region
   `test`. No external DERP map is configured.
3. Keep one TCP connection open for 120 seconds by default. Send and compare
   32 KiB of fresh random data each way per exchange, about once per second.
   Fail on a mismatch, EOF or an eight-second transfer timeout. Check that
   the number of TS2021 and DERP requests at vhttpd did not increase during
   the stream and that both original nodes remain online.
4. Stop only the test vhttpd. Confirm that key retrieval and the relay ping
   fail. Restart it and require fresh TS2021 and DERP connections, the same
   node IDs, node keys and IPs, and successful bidirectional TCP data on a
   new connection. No second login is issued.

Use `VHTTPD_DERP_SECONDS=1800 bash tests/e2e/headscale_proxy_test.sh` for a
30-minute stream. This is a local connectivity test. It does not test public
STUN, public NAT traversal, production load or preservation of an application
socket across a proxy restart.
