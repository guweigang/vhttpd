#!/bin/sh
# A timer turns an idle lane into a maintenance task. No other requests
# should be needed to wake the request arriving during that turn.
set -eu
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
bin=${VHTTPD_BIN:-$root/vhttpd}
case "$bin" in /*) ;; *) bin=$PWD/$bin;; esac
dir=$(mktemp -d)
cleanup(){
    if test -n "${pid:-}"; then
        kill "$pid" 2>/dev/null || :
        wait "$pid" 2>/dev/null || :
    fi
    rm -rf "$dir"
}
trap cleanup EXIT
cd "$dir"
port=${VHTTPD_TEST_PORT:-$((30000+$$%4000))}
cat >app.json <<'JSON'
{"schema_version":1,"id":"99af024c-bd7f-4759-8549-fa8466bac38c","name":"timer","version":"1.0.0","entry":"component.toml","variables":{"vjsx_queue_timeout_ms":{"default":"20000"},"vjsx_job_entry":{"default":"app.mts"}}}
JSON
cat >vhttpd.toml <<'TOML'
version = 2
include = ["component.toml"]
[observability]
event_log = "./events.ndjson"
TOML
cat >component.toml <<TOML
version = 2
[listeners.timer]
protocol = "http"
transport = "tcp"
host = "127.0.0.1"
port = $port
[engines.timer]
kind = "vjsx"
entry = "app.mts"
module_root = "."
signature_include = ["app.mts","app.json"]
runtime_profile = "node"
thread_count = 1
[adapters.timer]
kind = "http-handler"
engine = "engine:timer"
[[pipelines]]
id = "timer.manage"
group = "timer"
ingress = "listener:timer"
match.paths = ["/manage"]
egress = "adapter:timer"
TOML
cat >app.mts <<'JS'
let completed = false
export function http(ctx) {
  if(ctx.header("x-start")==="1"){
    setTimeout(()=>{
      const start=Date.now()
      while(Date.now()-start<250){}
      completed=true
      console.log("timer completed", Date.now()-start)
    },150)
  }
  return ctx.json({completed},200)
}
JS
"$bin" --config "$dir/vhttpd.toml" >server.log 2>&1 &
pid=$!
request(){
    curl --noproxy '*' -fsS --max-time 4 -H 'Content-Type: application/json' -d '{}' \
      -o response -w 'status=%{http_code} connect=%{time_connect} ttfb=%{time_starttransfer} total=%{time_total}\n' \
      "$@" "http://127.0.0.1:$port/manage"
}
for i in $(seq 1 100);do
    kill -0 "$pid" || { tail -10 server.log; exit 1; }
    if request >/dev/null 2>&1; then break; fi
    sleep .1
done
request -H 'X-Start: 1'
grep -q '"completed":false' response
sleep .22
if ! request; then
    # A subsequent release can reveal a stranded waiter on the old runtime.
    sleep .1
    request || :
    sleep .3
    tail -4 events.ndjson
    exit 1
fi
grep -q '"completed":true' response
echo 'PASS: waiting HTTP request resumed after idle timer'
