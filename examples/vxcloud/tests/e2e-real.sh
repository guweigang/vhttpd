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

polly_pid=""
db_name=postgres
db_password=""
psql_bin="$(find_pg psql)"

work_root="$(mktemp -d /tmp/vxcloud-e2e.XXXXXX)"
server_pid=""
pg_started=0

cleanup() {
  if [[ -n "$server_pid" ]]; then
    kill -TERM "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
  fi
  if [[ -n "$polly_pid" ]]; then
    kill -TERM "$polly_pid" 2>/dev/null || true
    wait "$polly_pid" 2>/dev/null || true
  fi
  if ((pg_started)); then
    "$pgctl_bin" -D "$work_root/postgres" -m fast -w stop >/dev/null 2>&1 || true
  fi
  rm -rf -- "$work_root"
}
trap cleanup EXIT

pg_port=$((50100 + $$ % 8000))
http_port=$((19600 + $$ % 200))
relay_port=$((http_port + 1))

if [[ -n "${POLLYD_BIN:-}" ]]; then
  export POLLYTREE_META_DIR="$work_root/meta"
  db_name=vxcloud
  db_password="$(openssl rand -hex 24)"
  printf '%s\n' "$db_password" | "$POLLYD_BIN" auth-bootstrap vxcloud_e2e
  "$POLLYD_BIN" --db vxcloud=memory --pg-port "$pg_port" --http-addr "127.0.0.1:$((relay_port+1))" >"$work_root/polly.log" 2>&1 &
  polly_pid=$!
  for _ in $(seq 1 80); do
    kill -0 "$polly_pid" || { cat "$work_root/polly.log" >&2; exit 1; }
    if PGPASSWORD="$db_password" "$psql_bin" -X -w -h 127.0.0.1 -p "$pg_port" -U vxcloud_e2e -d "$db_name" -c 'SELECT 1' >/dev/null 2>&1; then break; fi
    sleep 0.1
  done
else
  initdb_bin="$(find_pg initdb)"
  pgctl_bin="$(find_pg pg_ctl)"
  "$initdb_bin" -D "$work_root/postgres" -U vxcloud_e2e -A trust --encoding=UTF8 --no-locale >"$work_root/initdb.log" 2>&1
  "$pgctl_bin" -D "$work_root/postgres" -l "$work_root/postgres.log" -o "-h 127.0.0.1 -p $pg_port -k $work_root" -w start >/dev/null
  pg_started=1
fi

unset VXCLOUD_DRILL_FILE
if [[ "${VXCLOUD_UPGRADE_DRILL:-0}" == 1 ]]; then
  source "$repo_root/examples/vxcloud/tests/upgrade-rehearsal.sh"
  export VXCLOUD_DRILL_FILE="$work_root/rollback.json"
  upgrade_fixture
else
  PGPASSWORD="$db_password" "$psql_bin" -X -w -h 127.0.0.1 -p "$pg_port" -U vxcloud_e2e -d "$db_name" -v ON_ERROR_STOP=1 \
  -f "$repo_root/examples/vxcloud/schema-vxcloud-pgsql.sql" >"$work_root/schema.log"
fi

# Existing sites can safely reapply the operations migration.
PGPASSWORD="$db_password" "$psql_bin" -X -w -h 127.0.0.1 -p "$pg_port" -U vxcloud_e2e -d "$db_name" -v ON_ERROR_STOP=1 \
  -f "$repo_root/examples/vxcloud/migrate-operations.sql" -f "$repo_root/examples/vxcloud/migrate-0.8.sql" -f "$repo_root/examples/vxcloud/migrate-tasks.sql" >>"$work_root/schema.log"

test_entry=e2e-entry.mts
test_network=true
# Match the SDK test deadline for 54 sequential Relay chunks on slower hosts.
test_http_promise_ms=30000
source "$repo_root/examples/vxcloud/tests/loopback-config.sh"

export VXCLOUD_LEGACY_PREVIEW="${VXCLOUD_LEGACY_PREVIEW:-0}"
export VXCLOUD_PREVIEW_PORT=$((relay_port+3))
export VXCLOUD_PREVIEW_TOKEN="$(openssl rand -hex 32)"
export VXCLOUD_MASTER_KEY="e2e-master-key-for-real-vhttpd-test-32bytes"
export VXCLOUD_DATA_ROOT="$work_root/data"
export VXCLOUD_PUBLIC_BASE_URL="http://127.0.0.1:$http_port"
export VXCLOUD_RELAY_URL="ws://127.0.0.1:$relay_port/relay"
export VXCLOUD_DATABASE_BYTES=65536
export VXCLOUD_STORAGE_BYTES=10485760
export VXCLOUD_CALLS_PER_MINUTE=500
export VXCLOUD_EVENT_BYTES_PER_MINUTE=65536
export VXCLOUD_ADMIN_TOKEN="e2e-admin-secret"
export VMAN_CLOUD="$(openssl rand -hex 32)"
export VHTTPD_VJSX_BOOTSTRAP_TIMEOUT_MS="120000"

"$vhttpd_bin" --config "$work_root/vhttpd.toml" >"$work_root/server.log" 2>&1 &
server_pid=$!

ready=0
for _ in $(seq 1 480); do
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

if [[ -n "${VXCLOUD_DRILL_FILE:-}" ]]; then rollback_fixture; fi
