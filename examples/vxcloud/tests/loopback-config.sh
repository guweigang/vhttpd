# Shared loopback-only test configuration. Sourced by local test launchers.
# Mirror the installed job lane for the E2E entry in this disposable config.
if [[ "$test_entry" = e2e-entry.mts ]]; then
  sed 's/"default": "app.mts"/"default": "e2e-entry.mts"/' "$repo_root/examples/vxcloud/app.json" >"$work_root/app.json"
fi
[[ "${test_pool_size:-8}" = 1 || "${test_pool_size:-8}" = 8 ]] || exit 2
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
password = "$db_password"
database = "$db_name"
pool_size = ${test_pool_size:-8}
options = {socket = "$work_root/db.sock", pool_name = "vxcloud"}

[engines.vxcloud]
kind = "vjsx"
entry = "$repo_root/examples/vxcloud/tests/$test_entry"
module_root = "$repo_root/examples/vxcloud"
signature_exclude = [".runtime/**", "preview-worker/**", "cli/**", "sdk/**"]
runtime_profile = "node"
thread_count = 4
execution_timeout_ms = 5000
promise_timeout_ms = ${test_http_promise_ms:-10000}
memory_limit_mb = 128
enable_fs = true
enable_network = $test_network
websocket_dispatch = ${test_websocket:-false}
resources = ["resource:db/vxcloud"]

[engines.vxcloud_debug]
kind = "vjsx"
entry = "$repo_root/examples/vxcloud/debug-entry.mts"
module_root = "$repo_root/examples/vxcloud"
signature_exclude = [".runtime/**", "preview-worker/**", "cli/**", "sdk/**"]
runtime_profile = "node"
thread_count = 1
execution_timeout_ms = 5000
promise_timeout_ms = 10000
memory_limit_mb = 128
enable_fs = true
enable_network = false
resources = ["resource:db/vxcloud"]

[adapters.vxcloud_debug]
kind = "http-handler"
engine = "engine:vxcloud_debug"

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

# The primary engine must own upgrades before the separate debug lane.
[[pipelines]]
id = "vxcloud.realtime"
ingress = "listener:vxcloud"
match.paths = ["/realtime"]
egress = "adapter:vxcloud_http"

# The HTTP route gives the isolated resource engine a listener owner for Relay dispatch.
[[pipelines]]
id = "vxcloud.debug.health"
ingress = "listener:vxcloud"
match.paths = ["/healthz/debug"]
egress = "adapter:vxcloud_debug"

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
id = "workbench/remote/deploy.rollback.preview"
ingress = "relay:workbench"
egress = "adapter:vxcloud_relay_rpc"

[[pipelines]]
id = "workbench/remote/tasks"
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
id = "workbench/remote/debug.resource"
ingress = "relay:workbench"
egress = "adapter:vxcloud_debug"

[[pipelines]]
id = "workbench/remote/preview.source"
ingress = "relay:workbench"
egress = "adapter:vxcloud_relay_rpc"

[[pipelines]]
id = "workbench/remote/preview.verify"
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
