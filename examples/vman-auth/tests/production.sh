#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
deps=${NODE_PATH:-"$PWD/node_modules"}
tmp=$(mktemp -d)
trap 'rm -f "$tmp/check.mjs" "$tmp/test.log"; rmdir "$tmp"' EXIT
"$deps/.bin/esbuild" tests/production.mjs --bundle --platform=browser --external:node:* --format=esm --outfile="$tmp/check.mjs"
VMAN_PENDING="$tmp" VMAN_ROOT="$(openssl rand -hex 32)" GOOGLE_CLIENT_ID=test GOOGLE_CLIENT_SECRET=test GITHUB_CLIENT_ID=test GITHUB_CLIENT_SECRET=test "${VJSX_BIN:-vjsx}" -r node "$tmp/check.mjs" >"$tmp/test.log" 2>&1
cat "$tmp/test.log"
grep -q '^PASS production handler$' "$tmp/test.log"
