#!/usr/bin/env bash
# Opt-in integration test. Only disposable containers use Tailscale.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
binary=${VHTTPD_BIN:-"$root/vhttpd"}
work=$(mktemp -d)
hs=vh-headscale-$$
ts=vh-tailscale-$$
peer=vh-peer-$$
pid=
cleanup() {
  if [[ $? != 0 ]]; then
    tail -35 "$work/server.log" 2>/dev/null || true
    docker logs --tail 20 "$hs" 2>&1 || true
    docker logs --tail 25 "$ts" 2>&1 || true
    docker logs --tail 15 "$peer" 2>&1 || true
  fi
  docker rm -f "$peer" "$ts" "$hs" >/dev/null 2>&1 || true
  if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; wait "$pid" || true; fi
  rm -rf "$work"
}
trap cleanup EXIT
cat > "$work/config.yaml" <<'YAML'
disable_check_updates: true
server_url: https://host.docker.internal:18443
listen_addr: 0.0.0.0:8080
noise:
  private_key_path: /tmp/noise.key
prefixes:
  v4: 100.64.0.0/10
  v6: fd7a:115c:a1e0::/48
database:
  type: sqlite
  sqlite:
    path: /tmp/db.sqlite
derp:
  urls: []
  server:
    enabled: true
    region_id: 999
    region_code: test
    region_name: Test
    private_key_path: /tmp/derp.key
    stun_listen_addr: "0.0.0.0:3478"
    automatically_add_embedded_derp_region: true
dns:
  magic_dns: false
  override_local_dns: false
unix_socket: /tmp/headscale.sock
YAML
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj '/CN=host.docker.internal' \
  -addext 'subjectAltName=DNS:host.docker.internal' -keyout "$work/key.pem" -out "$work/cert.pem" 2>/dev/null
sed -e 's/^# \[listeners.web.tls\]/[listeners.web.tls]/' -e 's/^# enabled/enabled/' \
  -e "s|^# cert = .*|cert = \"$work/cert.pem\"|" -e "s|^# cert_key = .*|cert_key = \"$work/key.pem\"|" \
  "$root/examples/headscale/vhttpd.toml" > "$work/vhttpd.toml"
docker run -d --name "$hs" -p 127.0.0.1:18080:8080 \
  -v "$work/config.yaml:/etc/headscale/config.yaml:ro" \
  headscale/headscale:0.26.1 serve >/dev/null
get_key() {
  curl -fs --noproxy '*' --cacert "$work/cert.pem" --resolve host.docker.internal:18443:127.0.0.1 \
    'https://host.docker.internal:18443/key?v=106' | grep -qi publicKey
}
start_proxy() {
  "$binary" --config "$work/vhttpd.toml" >>"$work/server.log" 2>&1 &
  pid=$!
  for i in {1..40}; do
    kill -0 "$pid"
    if get_key; then return; fi
    sleep .3
  done
  return 1
}
start_proxy
# Confirm DERP negotiation and the first server-key frame on the same TLS listener.
python3 - "$work/cert.pem" <<'PYTHON'
import socket, ssl, sys
context = ssl.create_default_context(cafile=sys.argv[1])
with socket.create_connection(('127.0.0.1', 18443), timeout=5) as raw:
    with context.wrap_socket(raw, server_hostname='host.docker.internal') as sock:
        sock.sendall(b'GET /derp HTTP/1.1\r\nHost: host.docker.internal:18443\r\n'
                     b'Connection: Upgrade\r\nUpgrade: DERP\r\n\r\n')
        with sock.makefile('rb') as stream:
            status = stream.readline()
            assert b' 101 ' in status, status
            while stream.readline() not in (b'', b'\r\n'):
                pass
            assert stream.read(1) == b'\x01'
            print('DERP server key frame received')
PYTHON
docker exec "$hs" headscale users create tester
start_node() {
  local key
  key=$(docker exec "$hs" headscale preauthkeys create --user 1 --expiration 5m)
  docker run -d --name "$1" --cap-add NET_ADMIN -v "$work/cert.pem:/etc/ssl/certs/vhttpd.crt:ro" \
    --entrypoint tailscaled tailscale/tailscale:v1.82.5 --tun=userspace-networking --state=mem: \
    --no-logs-no-support --port=41641 >/dev/null
  docker exec "$1" tailscale up --timeout=25s --login-server=https://host.docker.internal:18443 \
    --auth-key="$key" --hostname="$2" --accept-dns=false
}
start_node "$ts" proxy-a
start_node "$peer" proxy-b
a=$(docker exec "$ts" tailscale ip -4)
b=$(docker exec "$peer" tailscale ip -4)
[[ $a == 100.* && $b == 100.* && $a != "$b" ]]
echo "Nodes: $a and $b"
for node in "$ts" "$peer"; do
  ip=$a
  if [[ $node == "$ts" ]]; then ip=$b; fi
  docker exec "$node" tailscale ping --timeout=2s --c=10 "$ip" | tee "$work/direct"
  grep -Eq 'via .*:[0-9]+ in ' "$work/direct"
done
stream() {
  python3 "$root/tests/e2e/headscale_stream.py" "$ts" "$peer" "$b" "$1" "$2"
}
stream 9080 0
for node in "$ts" "$peer"; do
  docker exec "$node" iptables -I OUTPUT -p udp ! --dport 53 -j DROP
  docker exec "$node" ip6tables -I OUTPUT -p udp ! --dport 53 -j DROP
done
relay_ping() {
  docker exec "$1" tailscale ping --c=1 --until-direct=false --timeout=3s "$2" | grep -F 'via DERP(test)'
}
wait_relay() {
  for i in {1..20}; do
    if relay_ping "$ts" "$b" && relay_ping "$peer" "$a"; then return 0; fi
    sleep 1
  done
  return 1
}
online() {
  docker exec "$hs" headscale nodes list -o json | python3 -c '
import json, sys
nodes = json.load(sys.stdin)
assert len(nodes) == 2 and all(n["online"] for n in nodes), "expected two online nodes"
for n in sorted(nodes, key=lambda n: n["id"]):
    print(n["id"], n["node_key"], n["ip_addresses"])
'
}
connections() {
  grep -c 'route proxy_post path=/ts2021 ' "$work/server.log"
  grep -c 'route proxy_get path=/derp ' "$work/server.log"
}
since=$SECONDS
wait_relay
echo "DERP fallback verified in $((SECONDS-since))s"
identity=$(online)
before=$(connections)
stream 9081 "${VHTTPD_DERP_SECONDS:-120}"
relay_ping "$ts" "$b"
relay_ping "$peer" "$a"
[[ $(online) == "$identity" ]]
after=$(connections)
echo "TS2021 and DERP requests before/after: $(echo "$before" | xargs) / $(echo "$after" | xargs)"
[[ $before == "$after" ]]

# Leave Headscale and both tailscaled processes running throughout the outage.
kill "$pid"
wait "$pid" || true
pid=
mv "$work/server.log" "$work/first.log"
if get_key || relay_ping "$ts" "$b"; then
  echo "unexpected connectivity while proxy is offline" >&2
  exit 1
fi
echo "Outage confirmed, restarting vhttpd"
since=$SECONDS
start_proxy
wait_relay
for i in {1..45}; do
  if [[ $(online 2>/dev/null) == "$identity" ]] && \
    [[ $(grep -c 'route proxy_post path=/ts2021 ' "$work/server.log") -ge 2 ]]; then break; fi
  sleep 1
done
[[ $(online) == "$identity" ]]
[[ $(grep -c 'route proxy_post path=/ts2021 ' "$work/server.log") -ge 2 ]]
[[ $(grep -c 'route proxy_get path=/derp ' "$work/server.log") -ge 2 ]]
echo "Recovered both original nodes in $((SECONDS-since))s"
stream 9082 5
relay_ping "$ts" "$b"
relay_ping "$peer" "$a"
