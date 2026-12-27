#!/bin/sh
set -eu
cd "$(dirname "$0")"
deps=${NODE_PATH:-"$PWD/node_modules"}
"$deps/.bin/esbuild" server.mjs --bundle --platform=browser --external:node:* --format=esm --target=es2020 --minify --legal-comments=inline --outfile=component/app.mts
