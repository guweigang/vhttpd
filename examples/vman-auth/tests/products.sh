#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
deps=${NODE_PATH:-"$PWD/node_modules"}
mail=${AGENTMAIL_DIR:-"$PWD/../../../agent-mail-mcp"}
tmp=$(mktemp -d)
trap 'rm -f "$tmp"/*; rmdir "$tmp"' EXIT
sed 's/^const deployment = "private"$/const deployment = "hosted"/' "$mail/app.mts" >"$tmp/mail.mts"
cp "$mail/polly-rows.mjs" "$tmp/"
"$deps/.bin/esbuild" tests/products.mjs --bundle --platform=browser --external:node:* --format=esm --alias:agentmail-hosted="$tmp/mail.mts" --banner:js='globalThis.vhttpdHost={managedAccess:(...a)=>globalThis.fixtureAccess(...a)};' --outfile="$tmp/check.mjs"
VMAN_PENDING="$tmp" VMAN_ROOT="$(openssl rand -hex 32)" VMAN_MAIL="$(openssl rand -hex 32)" VMAN_CLOUD="$(openssl rand -hex 32)" "${VJSX_BIN:-vjsx}" -r node "$tmp/check.mjs" | tee "$tmp/test.log"
grep -q '^PASS product activation' "$tmp/test.log"
