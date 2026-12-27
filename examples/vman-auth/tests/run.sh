#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
deps=${NODE_PATH:-"$PWD/node_modules"}
tmp=$(mktemp -d)
trap 'rm -f "$tmp/flow.js" "$tmp/log"; rmdir "$tmp"' EXIT
"$deps/.bin/esbuild" tests/social.mjs --minify --bundle --platform=browser --external:node:* --format=iife --outfile="$tmp/flow.js"
"${VJSX_BIN:-vjsx}" -r node "$tmp/flow.js" >"$tmp/log" 2>&1
cat "$tmp/log"
grep -q '^PASS VMan Auth$' "$tmp/log"
