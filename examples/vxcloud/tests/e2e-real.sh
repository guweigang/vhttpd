#!/usr/bin/env bash
set -euo pipefail

repo_root="$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../.." && pwd)"
vhttpd_bin="${VHTTPD_BIN:-$repo_root/vhttpd}"
[[ -x "$vhttpd_bin" ]] || { echo "Missing vhttpd binary: $vhttpd_bin" >&2; exit 1; }

find_pg() {
  local name=$1
  if command -v "$name" >/dev/null 2>&1; then command -v "$name"
  elif [[ -x "/Applications/Postgres.app/Contents/Versions/latest/bin/$name" ]]; then
    printf '%s\n' "/Applications/Postgres.app/Contents/Versions/latest/bin/$name"
  else echo "Missing PostgreSQL tool: $name" >&2; return 1; fi
}

initdb_bin="$(find_pg initdb)"
pgctl_bin="$(find_pg pg_ctl)"
psql_bin="$(find_pg psql)"

work_root="$(mktemp -d /tmp/vxcloud-e2e.XXXXXX)"
server_pid=""
pg_started=0

cleanup() {
  if [[ -n "$server_pid" ]]; then
    kill -TERM "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
  fi
  if ((pg_started)); then
    "$pgctl_bin" -D "$work_root/postgres" -m fast -w stop >/dev/null 2>&1 || true
  fi
  rm -rf -- "$work_root"
}
trap cleanup EXIT

"$initdb_bin" -D "$work_root/postgres" -U vxcloud_e2e -A trust --encoding=UTF8 --no-locale >"$work_root/initdb.log" 2>&1
pg_port=$((50100 + $$ % 8000))
http_port=$((19600 + $$ % 200))
relay_port=$((http_port + 1))

"$pgctl_bin" -D "$work_root/postgres" -l "$work_root/postgres.log" -o "-h 127.0.0.1 -p $pg_port -k $work_root" -w start >/dev/null
pg_started=1

"$psql_bin" -h 127.0.0.1 -p "$pg_port" -U vxcloud_e2e -d postgres -v ON_ERROR_STOP=1 \
  -f "$repo_root/examples/vxcloud/schema-vxcloud-pgsql.sql" >"$work_root/schema.log"

cat >"$work_root/vhttpd.toml" <<TOML
version = 2

[server]
pid_file = "$work_root/vhttpd.pid"

[observability]
event_log = "$work_root/events.ndjson"

[listeners.vxcloud]
protocol = "http"
transport = "tcp"
host = "127.0.0.1"
port = $http_port

[listeners.relay_edge]
protocol = "http"
transport = "tcp"
host = "127.0.0.1"
port = $relay_port

[resources.db.vxcloud]
kind = "pgsql"
host = "127.0.0.1"
port = $pg_port
username = "vxcloud_e2e"
password = ""
database = "postgres"
pool_size = 8
options = {socket = "$work_root/db.sock", pool_name = "vxcloud"}

[engines.vxcloud]
kind = "vjsx"
entry = "$repo_root/examples/vxcloud/tests/e2e-entry.mts"
module_root = "$repo_root/examples/vxcloud"
runtime_profile = "node"
thread_count = 2
execution_timeout_ms = 5000
promise_timeout_ms = 10000
memory_limit_mb = 128
enable_fs = true
enable_network = true
resources = ["resource:db/vxcloud"]

[adapters.vxcloud_http]
kind = "http-handler"
engine = "engine:vxcloud"

[adapters.vxcloud_relay_auth]
kind = "http-handler"
engine = "engine:vxcloud"

[adapters.vxcloud_relay_rpc]
kind = "http-handler"
engine = "engine:vxcloud"

[adapters.vxcloud_takeover_control]
kind = "debug-control"
options.route = "debug/http"

[relays.workbench]
mode = "hub"
carrier = "websocket"
listener = "listener:relay_edge"
path = "/relay"
multi_session = true
auth_adapter = "adapter:vxcloud_relay_auth"
auth_route = "relay/auth"

[[pipelines]]
id = "vxcloud.http"
ingress = "listener:vxcloud"
match.paths = ["*"]
egress = "adapter:vxcloud_http"

[[pipelines]]
id = "workbench/remote/capabilities"
ingress = "relay:workbench"
egress = "adapter:vxcloud_relay_rpc"

[[pipelines]]
id = "workbench/remote/envs.list"
ingress = "relay:workbench"
egress = "adapter:vxcloud_relay_rpc"

[[pipelines]]
id = "workbench/remote/deploy.prepare"
ingress = "relay:workbench"
egress = "adapter:vxcloud_relay_rpc"

[[pipelines]]
id = "workbench/remote/deploy.commit"
ingress = "relay:workbench"
egress = "adapter:vxcloud_relay_rpc"

[[pipelines]]
id = "workbench/remote/releases.list"
ingress = "relay:workbench"
egress = "adapter:vxcloud_relay_rpc"

[[pipelines]]
id = "workbench/remote/deploy.rollback"
ingress = "relay:workbench"
egress = "adapter:vxcloud_relay_rpc"

[[pipelines]]
id = "workbench/remote/vars.list"
ingress = "relay:workbench"
egress = "adapter:vxcloud_relay_rpc"

[[pipelines]]
id = "workbench/remote/vars.upsert"
ingress = "relay:workbench"
egress = "adapter:vxcloud_relay_rpc"

[[pipelines]]
id = "workbench/remote/logs.query"
ingress = "relay:workbench"
egress = "adapter:vxcloud_relay_rpc"

[[pipelines]]
id = "debug/control"
ingress = "relay:workbench"
egress = "adapter:vxcloud_takeover_control"
TOML

export VXCLOUD_MASTER_KEY="e2e-master-key-for-real-vhttpd-test-32bytes"
export VXCLOUD_DATA_ROOT="$work_root/data"
export VXCLOUD_PUBLIC_BASE_URL="http://127.0.0.1:$http_port"
export VXCLOUD_RELAY_URL="ws://127.0.0.1:$relay_port/relay"
export VXCLOUD_ADMIN_TOKEN="e2e-admin-secret"
export VMAN_CLOUD="$(openssl rand -hex 32)"
export VHTTPD_VJSX_BOOTSTRAP_TIMEOUT_MS="120000"

"$vhttpd_bin" --config "$work_root/vhttpd.toml" >"$work_root/server.log" 2>&1 &
server_pid=$!

ready=0
for _ in $(seq 1 80); do
  if curl -fsS "http://127.0.0.1:$http_port/healthz" >/dev/null 2>&1; then
    ready=1
    break
  fi
  sleep 0.25
done
if (( ! ready )); then
  echo "vhttpd failed to become ready:" >&2
  tail -n 80 "$work_root/server.log" >&2
  exit 1
fi

export VXCLOUD_BASE_URL="http://127.0.0.1:$http_port"
export VXCLOUD_RELAY_PORT="$relay_port"
if ! node "$repo_root/examples/vxcloud/tests/e2e-real.mjs"; then
  echo "=== server.log ===" >&2
  tail -n 100 "$work_root/server.log" >&2
  exit 1
fi
