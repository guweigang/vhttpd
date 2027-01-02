#!/bin/sh
set -eu
cd "$(dirname "$0")"
deps=${NODE_PATH:-"$PWD/node_modules"}
"$deps/.bin/esbuild" server.mjs --bundle --platform=browser --external:node:* --format=esm --target=es2020 --minify --legal-comments=inline --outfile=component/app.mts
# Ship a standalone HTML page without a second browser module request.
node --input-type=module <<'JS'
import fs from 'node:fs'
const file = 'component/index.html'
const html = fs.readFileSync(file,'utf8')
const marker = /\/\* auth-browser:start \*\/[\s\S]*?\/\* auth-browser:end \*\//
if (!marker.test(html)) throw Error('missing auth-browser markers')
const sdk = fs.readFileSync('../../sdk/vjsx/auth-browser.mjs','utf8').replace(/^export /gm,'')
fs.writeFileSync(file,html.replace(marker,()=> '/* auth-browser:start */\n'+sdk+'/* auth-browser:end */'))
JS
