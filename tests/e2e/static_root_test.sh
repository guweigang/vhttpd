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
mkdir -p "$work/public"/{docs,external,private,empty,linked}
printf home >"$work/public/index.html"
printf docs >"$work/public/docs/index.html"
printf english >"$work/public/en.html"
printf single >"$work/one.html"
printf custom >"$work/public/static/start.html"
ln -s ../../public-other/secret.txt "$work/public/external/index.html"
ln -s ../.runtime/credentials/key.txt "$work/public/private/index.html"
ln -s ../docs/index.html "$work/public/linked/index.html"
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
index = "index.html"
[adapters.assets]
kind = "static"
root = "./root"
index = "start.html"
[adapters.single]
kind = "static"
root = "./one.html"
[adapters.plain]
kind = "static"
root = "./root"
[transforms.english]
kind = "native"
handler = "http.rewrite"
target = "/en.html"
[transforms.outside]
kind = "native"
handler = "http.rewrite"
target = "/../public-other/secret.txt"
[transforms.guide]
kind = "native"
handler = "http.rewrite"
target = "/docs/"
[[pipelines]]
id = "static.single"
ingress = "listener:web"
match.hosts = ["single.test"]
match.paths = ["*"]
egress = "adapter:single"
[[pipelines]]
id = "static.plain"
ingress = "listener:web"
match.hosts = ["plain.test"]
match.paths = ["*"]
egress = "adapter:plain"
[[pipelines]]
id = "static.english"
ingress = "listener:web"
match.paths = ["/en"]
transforms = ["transform:english"]
egress = "adapter:files"
[[pipelines]]
id = "static.outside"
ingress = "listener:web"
match.paths = ["/outside"]
transforms = ["transform:outside"]
egress = "adapter:files"
[[pipelines]]
id = "static.guide"
ingress = "listener:web"
match.paths = ["/guide"]
transforms = ["transform:guide"]
egress = "adapter:files"
[[pipelines]]
id = "static.assets"
ingress = "listener:web"
match.paths = ["/static/*"]
egress = "adapter:assets"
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
expect_asset() {
    local path=$1 expected=$2 host=${3:-localhost} body status
    body=$(request -f -H "Host: $host" "$base$path")
    status=$(request -I -H "Host: $host" -o /dev/null -w '%{http_code}' "$base$path")
    if [[ $body != "$expected" || $status != 200 ]]; then
        echo "Unexpected GET body or HEAD status for $host$path ($status)" >&2
        exit 1
    fi
}
expect_asset /static/ok.txt asset
expect_asset /static/alias.txt asset
expect_asset /home.txt asset
expect_asset / home
expect_asset '/docs/?lang=en' docs
expect_asset /linked/ docs
expect_asset '/guide?lang=en' docs
expect_asset /static/ custom
expect_asset '/en?lang=en' english
expect_asset / single single.test
[[ $(request -H 'Host: single.test' -o /dev/null -w '%{http_code}' "$base/en.html") == 404 ]]
[[ $(request -H 'Host: plain.test' -o /dev/null -w '%{http_code}' "$base/") == 404 ]]
for path in /static/../../public-other/secret.txt /../public-other/secret.txt \
            /external/ /private/ /empty/ /outside /docs/../ \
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
echo 'PASS: static root confinement, indexes, rewrites and single-file roots'
