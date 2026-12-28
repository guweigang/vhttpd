#!/usr/bin/env bash
# A VJSX wait must release both the single JS lane and the HTTP reactor.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
bin=${VHTTPD_BIN:-$root/vhttpd}
work=$(mktemp -d)
cleanup() {
    if [[ -n ${pid:-} ]]; then
        kill "$pid" 2>/dev/null || true
        wait "$pid" || true
    fi
    rm -rf "$work"
}
trap cleanup EXIT
port=${MCP_TEST_PORT:-$((23000 + $$ % 15000))}
base=http://127.0.0.1:$port
cat >"$work/vhttpd.toml" <<TOML
version = 2
[listeners.wait]
protocol = "http"
transport = "tcp"
host = "127.0.0.1"
port = $port
http_workers = 1
[engines.wait]
kind = "vjsx"
entry = "app.mts"
module_root = "."
runtime_profile = "node"
thread_count = 1
[adapters.rpc]
kind = "mcp"
engine = "engine:wait"
[adapters.health]
kind = "http-handler"
engine = "engine:wait"
[[pipelines]]
id = "wait.rpc"
ingress = "listener:wait"
match.paths = ["/mcp"]
egress = "adapter:rpc"
[[pipelines]]
id = "wait.health"
ingress = "listener:wait"
match.paths = ["/"]
egress = "adapter:health"
TOML
cat >"$work/app.mts" <<'JS'
let started = 0
export function mcp() {
  return { serverInfo: {name:"test",version:"1"}, tools: { wait: {
    description: "Wait for a change",
    wait() { started++; return {key:"example",ms:3000} },
    empty() { return true },
    call() { return {timed_out:true} }
  }}}
}
export function http(ctx) { return ctx.text(String(started)) }
JS
"$bin" --config "$work/vhttpd.toml" >"$work/server.log" 2>&1 &
pid=$!
for ((i=0; i<100; i++)); do
    if ! kill -0 "$pid"; then tail "$work/server.log"; exit 1; fi
    if curl --noproxy '*' -fs "$base/" | grep -qx 0; then break; fi
    sleep .1
done
for n in 1 2; do
    curl --noproxy '*' --max-time 8 -fsS -o "$work/$n.json" \
        -H 'Content-Type: application/json' \
        -d '{"jsonrpc":"2.0","method":"tools/call","params":{"name":"wait","arguments":{}},"id":1}' \
        "$base/mcp" &
    jobs[$n]=$!
done
# Both calls must have entered the tool while neither has returned.
for ((i=0; i<15; i++)); do
    count=$(curl --noproxy '*' -fsS --max-time 2 "$base/")
    if [[ $count == 2 ]]; then break; fi
    sleep .1
done
[[ $count == 2 ]]
for n in 1 2; do
    kill -0 "${jobs[$n]}"
done
for n in 1 2; do
    wait "${jobs[$n]}"
    grep -q timed_out "$work/$n.json"
done
echo 'PASS: two MCP waits and a health check on one HTTP worker and one VJSX lane'
