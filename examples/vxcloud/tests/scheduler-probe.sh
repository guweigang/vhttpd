#!/usr/bin/env bash
# Same binary, same watched directory, no database or business handler.
set -eu
root="$(cd "$(dirname "$0")/.." && pwd)"
bin="${VHTTPD_BIN:-$root/../../vhttpd}"
scratch=$(mktemp -d /tmp/vx-tick.XXXXXX)
port=$((28500 + $$%2000))
trap 'if [[ -n "${pid:-}" ]]; then kill "$pid" 2>/dev/null || true; wait "$pid" || true; fi; rm -rf "$scratch"' EXIT
for mode in default scoped; do
  dir="$scratch/$mode"
  mkdir "$dir"
  extra=''
  if [[ "$mode" == scoped ]]; then
    extra=$(grep '^signature_exclude' "$root/component.toml" | head -1)
    test -n "$extra" || extra='signature_exclude = [".runtime/**","preview-worker/**","cli/**","sdk/**"]'
  fi
  cat >"$dir/entry.mts" <<JS
import fs from 'node:fs';
export function app_startup(runtime){runtime.schedule('clock',1,'tick')}
export const jobs={tick(){const n=Date.now();fs.writeFileSync('$dir/'+n+'.tick','1')}};
export default function handle(ctx){return ctx.json({ok:true},200)}
JS
  cat >"$dir/config.toml" <<TOML
version=2
[server]
pid_file="$dir/pid"
[listeners.test]
protocol="http"
transport="tcp"
host="127.0.0.1"
port=$port
[engines.test]
kind="vjsx"
entry="$dir/entry.mts"
module_root="$dir"
signature_root="$root"
$extra
runtime_profile="node"
enable_fs=true
thread_count=1
[adapters.test]
kind="http-handler"
engine="engine:test"
[[pipelines]]
id="test"
ingress="listener:test"
match.paths=["*"]
egress="adapter:test"
TOML
  env -i PATH="$PATH" HOME="$dir" VHTTPD_VJSX_BOOTSTRAP_TIMEOUT_MS=120000 "$bin" --config "$dir/config.toml" >"$dir/server.log" 2>&1 &
  pid=$!
  for i in {1..480}; do
    kill -0 "$pid" || { tail -5 "$dir/server.log";exit 1; }
    if curl --noproxy '*' -fsS "http://127.0.0.1:$port/" >/dev/null 2>&1; then break;fi
    sleep .25
  done
  sleep 25
  kill "$pid";wait "$pid" || true;pid=''
  python3 - "$dir" <<'PY'
import sys,pathlib
p=pathlib.Path(sys.argv[1])
a=sorted(int(x.stem) for x in p.glob('*.tick'))
print(p.name,'ticks',len(a),'gaps_ms',[j-i for i,j in zip(a,a[1:])])
assert a
PY
done
