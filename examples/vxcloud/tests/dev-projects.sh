#!/usr/bin/env bash
# Persistent isolated development tenants, with temporary process and socket files.
set -euo pipefail
umask 077
repo_root="$(cd "$(dirname "$0")/../../.." && pwd)"
cd "$repo_root/examples/vxcloud"
state="$PWD/.runtime/projects-dev"
native_host=
if [[ "${1:-}" == --native ]]; then
  state="$PWD/.runtime/native-dev"
  native_host="${2:?Specify the trusted Wi-Fi IPv4 address}"
  python3 - "$native_host" <<'CHECK'
import ipaddress, sys
ip=ipaddress.IPv4Address(sys.argv[1])
if not any(ip in ipaddress.ip_network(cidr) for cidr in ('10.0.0.0/8','172.16.0.0/12','192.168.0.0/16')): sys.exit('Private IPv4 required')
CHECK
fi
work_root="$(mktemp -d /tmp/vxdev.XXXXXX)"
if [[ "${1:-}" == --client-test ]]; then
  state="$work_root/clients"
fi
mkdir -p "$state"
mkdir "$state/active" || { echo 'A development instance is already active'; exit 1; }
cleanup() {
  if [[ -n "${server_pid:-}" ]]; then kill -TERM "$server_pid" 2>/dev/null || true; wait "$server_pid" || true; fi
  if [[ -n "${polly_pid:-}" ]]; then kill -TERM "$polly_pid" 2>/dev/null || true; wait "$polly_pid" || true; fi
  rmdir "$state/active"
  rm -rf -- "$work_root"
}
trap cleanup EXIT
db_name=vxcloud
pg_port=53941
http_port=21341
relay_port=21342
db_http=21343
if [[ "${1:-}" == --client-test ]]; then
  pg_port=53951
  http_port=21541
  relay_port=21542
  db_http=21543
fi
pollyd="$repo_root/../pollytree/build/pollyd"
export POLLYTREE_META_DIR="$state/meta"
python3 - "$pg_port" "$http_port" "$relay_port" "$db_http" <<'PY'
import socket, sys
ports=[]
for port in map(int,sys.argv[1:]):
 s=socket.socket();s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1);s.bind(('127.0.0.1',port));ports.append(s)
PY
for key in master admin broker password; do
  if [[ ! -f "$state/$key" ]]; then openssl rand -hex 32 >"$state/$key"; fi
done
db_password="$(cat "$state/password")"
if [[ ! -f "$state/initialized" ]]; then
  printf '%s\n' "$db_password" | "$pollyd" auth-bootstrap vxcloud_e2e
  touch "$state/initialized"
fi
if [[ ! -f "$state/vxcloud.db" ]]; then
  "$repo_root/../pollytree/build/polly" init --engine file "$state/vxcloud.db"
fi
"$pollyd" --db "vxcloud=file:$state/vxcloud.db" --pg-port "$pg_port" --http-addr 127.0.0.1:"$db_http" >"$state/polly.log" 2>&1 &
polly_pid=$!
db() { PGPASSWORD="$db_password" psql -X -w -h 127.0.0.1 -p "$pg_port" -U vxcloud_e2e -d vxcloud -v ON_ERROR_STOP=1 "$@"; }
for _ in $(seq 1 80); do
  kill -0 "$polly_pid" || { tail "$state/polly.log"; exit 1; }
  if db -c 'SELECT 1' >/dev/null 2>&1; then break; fi
  sleep .1
done
kill -0 "$polly_pid"
if [[ ! -f "$state/schema" ]]; then
  db -f schema-vxcloud-pgsql.sql >"$state/schema.log"
  db -f migrate-operations.sql >>"$state/schema.log"
  touch "$state/schema"
fi
if [[ ! -f "$state/schema-08" ]]; then
  db -f migrate-0.8.sql >>"$state/schema.log"
  touch "$state/schema-08"
fi
if [[ ! -f "$state/schema-tasks" ]]; then
  db -f migrate-tasks.sql >>"$state/schema.log"
  touch "$state/schema-tasks"
fi
db -f migrate-capacity.sql >>"$state/schema.log"
if ! db -c 'SELECT trace_json FROM wcp_function_logs LIMIT 0' >/dev/null 2>&1; then
  db -f migrate-monitoring.sql >>"$state/schema.log"
fi
if ! db -c 'SELECT cron_expr FROM wcp_tasks LIMIT 0' >/dev/null 2>&1; then
  db -f migrate-task-scheduling.sql >>"$state/schema.log"
fi
node tests/prepare-meetup.mjs
server_bin="$repo_root/vhttpd"
if [[ "${1:-}" == --dual || "${1:-}" == --client-test || -n "$native_host" ]] && [[ -x "$PWD/.runtime/vhttpd-dual" ]]; then
  server_bin="$PWD/.runtime/vhttpd-dual"
fi
server_bin="${VHTTPD_BIN:-$server_bin}"
test_entry=projects-entry.mts
test_websocket=true
test_network=false
source tests/loopback-config.sh
if [[ -n "$native_host" ]]; then
  cat >>"$work_root/vhttpd.toml" <<NATIVE
[listeners.native_dev]
protocol = "http"
transport = "tcp"
host = "$native_host"
port = 21471

[engines.native_dev]
kind = "vjsx"
entry = "$PWD/tests/native-entry.mts"
module_root = "$PWD"
signature_exclude = [".runtime/**", "preview-worker/**", "cli/**", "sdk/**"]
runtime_profile = "node"
thread_count = 2
execution_timeout_ms = 5000
promise_timeout_ms = 15000
memory_limit_mb = 128
enable_fs = true
enable_network = true
websocket_dispatch = true
resources = ["resource:db/vxcloud"]

[adapters.native_dev]
kind = "http-handler"
engine = "engine:native_dev"

[[pipelines]]
id = "native.dev"
ingress = "listener:native_dev"
match.paths = ["*"]
egress = "adapter:native_dev"
NATIVE
fi
env -i VXCLOUD_NATIVE_HOST="$native_host" VXCLOUD_PROJECTS="$HOME/WeChatProjects" MEETUP_REALTIME_SIGNING_KEY="$(openssl rand -hex 32)" PATH="$PATH" HOME="$work_root" VXCLOUD_MASTER_KEY="$(cat "$state/master")" VXCLOUD_ADMIN_TOKEN="$(cat "$state/admin")" \
  VXCLOUD_DATA_ROOT="$state/data" VXCLOUD_DEV_BROKER="$(cat "$state/broker")" VMAN_CLOUD="$(openssl rand -hex 32)" \
  VXCLOUD_PUBLIC_BASE_URL="http://127.0.0.1:$http_port" VXCLOUD_RELAY_URL="ws://127.0.0.1:$relay_port/relay" \
  VHTTPD_VJSX_BOOTSTRAP_TIMEOUT_MS=120000 "$server_bin" --config "$work_root/vhttpd.toml" >"$state/server.log" 2>&1 &
server_pid=$!
for _ in $(seq 1 480); do
  kill -0 "$server_pid" || { tail -8 "$state/server.log"; exit 1; }
  if curl --noproxy '*' -fsS "http://127.0.0.1:$http_port/healthz" >/dev/null 2>&1; then
    echo "Local development ready at http://127.0.0.1:$http_port"
    if [[ "${1:-}" == --client-test ]]; then
      node tests/projects-dev.mjs client-init "$state"
      rc=0
      node tests/native-clients.mjs "$state" || rc=$?
      failures=$(db -Atc 'SELECT function_name,status,error_code,message FROM wcp_function_logs WHERE status>=500')
      if [[ -n "$failures" ]]; then
        printf '%s\n' "$failures" | cut -c1-200
        exit 1
      fi
      exit "$rc"
    fi
    wait "$server_pid"
    exit
  fi
  sleep .25
done
exit 1
