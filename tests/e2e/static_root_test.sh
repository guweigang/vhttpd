#!/usr/bin/env bash
set -euo pipefail

repo=$(cd "$(dirname "$0")/../.." && pwd)
bin=${VHTTPD_BIN:-$repo/vhttpd}
work=$(mktemp -d)
cleanup() {
    if [[ -n ${pid:-} ]]; then
        kill "$pid" 2>/dev/null || true
        wait "$pid" || true
    fi
    rm -rf "$work"
}
trap cleanup EXIT

mkdir -p "$work/public/static" "$work/public-other" "$work/public/.runtime/credentials"
printf asset >"$work/public/static/ok.txt"
printf outside >"$work/public-other/secret.txt"
printf private >"$work/public/.runtime/credentials/key.txt"
ln -s static/ok.txt "$work/public/home.txt"
ln -s ../../static/ok.txt "$work/public/.runtime/credentials/alias.txt"
ln -s public "$work/root"
ln -s ok.txt "$work/public/static/alias.txt"
ln -s ../../public-other "$work/public/static/outside"
ln -s ../.runtime/credentials/key.txt "$work/public/static/key.txt"
port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
base=http://127.0.0.1:$port
cat >"$work/server.toml" <<TOML
version = 2
[listeners.web]
protocol = "http"
transport = "tcp"
host = "127.0.0.1"
port = $port
[adapters.files]
kind = "static"
root = "./root"
[[pipelines]]
id = "static.assets"
ingress = "listener:web"
match.paths = ["/static/*"]
egress = "adapter:files"
[[pipelines]]
id = "static.all"
ingress = "listener:web"
match.paths = ["*"]
egress = "adapter:files"
TOML

"$bin" --config "$work/server.toml" >"$work/server.log" 2>&1 &
pid=$!
request() {
    curl --noproxy '*' --path-as-is --max-time 3 -sS "$@"
}
for ((i=0; i<100; i++)); do
    if ! kill -0 "$pid"; then tail "$work/server.log"; exit 1; fi
    if request -f "$base/static/ok.txt" 2>/dev/null | grep -qx asset; then break; fi
    sleep .1
done
[[ $(request -f "$base/static/ok.txt") == asset ]]
[[ $(request -f "$base/static/alias.txt") == asset ]]
[[ $(request -f "$base/home.txt") == asset ]]
for path in /static/../../public-other/secret.txt /../public-other/secret.txt \
            /static/outside/secret.txt /static/key.txt /.runtime/credentials/key.txt \
            /.runtime/credentials/alias.txt /static/missing.txt; do
    for method in GET HEAD; do
        flags=(-X GET)
        if [[ $method == HEAD ]]; then flags=(-I); fi
        status=$(request "${flags[@]}" -o /dev/null -w '%{http_code}' "$base$path")
        if [[ $status != 404 ]]; then
            echo "Expected 404 for $method $path, got $status" >&2
            exit 1
        fi
    done
done
echo 'PASS: static root confinement'
