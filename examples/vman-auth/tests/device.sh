#!/usr/bin/env bash
# The test identity service and virtual authenticator never use a production RP.
set -euo pipefail
umask 077
root=$(cd "$(dirname "$0")/../../.." && pwd)
bin=${VHTTPD_BIN:-$root/vhttpd}
work=$(mktemp -d)
pid=''
cleanup() {
  if [[ -n "$pid" ]];then kill "$pid" 2>/dev/null || true;wait "$pid" 2>/dev/null || true;fi
  rm -rf -- "$work"
}
trap cleanup EXIT
mkdir "$work"/{component,instance,keys,pending}
mode=${1:-vman}
name=vmanauth
if [[ "$mode" == standalone || "$mode" == legacy ]];then
  name=passkeydemo
  sh "$root/examples/auth-passkey/build.sh" "$work/component"
  if [[ "$mode" == legacy ]];then
    cat "$root/examples/vman-auth/tests/legacy-enroll.js" >>"$work/component/app.mts"
  fi
else
  for f in app.mts app.json component.toml index.html;do
    sed -e 's/auth\.vman\.pub/identity.example.test/g' -e 's/19887/18957/g' "$root/examples/vman-auth/component/$f" >"$work/component/$f"
  done
  # Multiple independent browser sessions share one loopback IP in this fixture.
  sed -e 's/"managed_sensitive_limit": {"default":"45"}/"managed_sensitive_limit": {"default":"120"}/' "$work/component/app.json" >"$work/test.json"
  mv "$work/test.json" "$work/component/app.json"
fi
v -path "$root/src|@vlib|@vmodules" -o "$work/install" "$root/examples/vman-auth/tests/install.v"
"$work/install" "$work/component" "$work/instance" "$name"
openssl rand -hex 32 >"$work/keys/master.key"
(
  cd "$work/instance"
  unset GOOGLE_CLIENT_ID GOOGLE_CLIENT_SECRET GITHUB_CLIENT_ID GITHUB_CLIENT_SECRET
  export VHTTPD_WORKSPACE_DIR="$work/keys" VMAN_PENDING="$work/pending"
  export VMAN_ROOT=$(openssl rand -hex 32) VMAN_CLOUD=$(openssl rand -hex 32) VMAN_MAIL=$(openssl rand -hex 32)
  if [[ "$name" == passkeydemo ]];then unset VMAN_ROOT VMAN_CLOUD VMAN_MAIL VMAN_PENDING;fi
  exec "$bin" --config "$PWD/vhttpd.toml"
) >"$work/server.log" 2>&1 &
pid=$!
for ((i=0;i<100;i++)); do
  kill -0 "$pid"
  if grep -q 'listening on http://127.0.0.1:18957/' "$work/server.log";then break;fi
  sleep .2
done
grep -q 'listening on http://127.0.0.1:18957/' "$work/server.log"
node "$root/examples/vman-auth/tests/device.cjs" "$mode"
