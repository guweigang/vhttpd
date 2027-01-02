#!/bin/sh
set -eu
cd "$(dirname "$0")"
out=${1:-dist}
mkdir -p "$out"
cp app.json component.toml index.html ../../sdk/vjsx/auth-browser.mjs "$out/"
"${ESBUILD:-esbuild}" server.mjs --bundle --format=esm --platform=browser --external:node:* --outfile="$out/app.mts"
