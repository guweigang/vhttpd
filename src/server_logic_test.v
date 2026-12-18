module main

import admin
import executor
import upstream.transport
import config
import json2 as json
import os
import time
import provider
import worker
import server_lifecycle
import runtime_plan

fn new_shutdown_test_lifecycle() executor.LogicExecutorLifecycle {
	return executor.LogicExecutorLifecycle{
		name_fn:              fn () string {
			return 'test_shutdown_lifecycle'
		}
		prepare_bootstrap_fn: fn (args []string, cfg config.VhttpdConfig, mut state executor.ExecutorBootstrapState) ! {
			_ = args
			_ = cfg
			_ = state
		}
		start_fn:             fn (mut ctx executor.LifecycleRuntimeContext) {
			_ = ctx
		}
		stop_fn:              fn (mut ctx executor.LifecycleRuntimeContext) {
			ctx.emit_event('test.executor.stopped', {
				'source': 'lifecycle'
			})
		}
	}
}

struct TestShutdownProviderRuntime {}

struct TestShutdownProvider {}

fn (mut p TestShutdownProvider) init(mut ctx provider.RuntimeContext) ! {
	_ = ctx
	return
}

fn (mut p TestShutdownProvider) start(mut ctx provider.RuntimeContext) ! {
	_ = ctx
	return
}

fn (mut p TestShutdownProvider) stop(mut ctx provider.RuntimeContext) ! {
	_ = ctx
	return
}

fn (mut p TestShutdownProvider) snapshot(mut ctx provider.RuntimeContext) string {
	_ = ctx
	return '{}'
}

fn (mut r TestShutdownProviderRuntime) start(mut ctx provider.RuntimeContext) ! {
	_ = ctx
	return
}

fn (mut r TestShutdownProviderRuntime) stop(mut ctx provider.RuntimeContext) ! {
	_ = r
	ctx.emit('test.provider.stopped', {
		'source': 'provider'
	})
	return
}

fn (mut r TestShutdownProviderRuntime) snapshot(mut ctx provider.RuntimeContext) string {
	_ = ctx
	return '{}'
}

struct TestShutdownLogicExecutorState {
mut:
	close_called bool
}

struct TestShutdownLogicExecutor {
mut:
	state &TestShutdownLogicExecutorState = unsafe { nil }
}

fn (e TestShutdownLogicExecutor) model() executor.LogicExecutorModel {
	_ = e
	return .embedded
}

fn (e TestShutdownLogicExecutor) kind() string {
	_ = e
	return 'test_shutdown_executor'
}

fn (e TestShutdownLogicExecutor) provider() string {
	_ = e
	return 'test_shutdown_executor'
}

fn (e TestShutdownLogicExecutor) admin_details() executor.LogicExecutorAdminDetails {
	_ = e
	return executor.LogicExecutorAdminDetails{
		kind:     'test_shutdown_executor'
		provider: 'test_shutdown_executor'
		model:    executor.LogicExecutorModel.embedded.str()
	}
}

fn (e TestShutdownLogicExecutor) warmup(mut app executor.AppFacade) ! {
	_ = e
	_ = app
}

fn (e TestShutdownLogicExecutor) close() {
	if isnil(e.state) {
		return
	}
	mut state := e.state
	state.close_called = true
}

fn (e TestShutdownLogicExecutor) dispatch_http(mut app executor.AppFacade, req executor.HttpLogicDispatchRequest) !executor.HttpLogicDispatchOutcome {
	_ = e
	_ = app
	_ = req
	return error('not_used')
}

fn (e TestShutdownLogicExecutor) open_websocket_session(mut app executor.AppFacade, req executor.WebSocketSessionOpenRequest) !executor.WebSocketSessionOpenOutcome {
	_ = e
	_ = app
	_ = req
	return error('not_used')
}

fn (e TestShutdownLogicExecutor) dispatch_stream(mut app executor.AppFacade, req transport.StreamDispatchRequest) !transport.StreamDispatchResponse {
	_ = e
	_ = app
	_ = req
	return error('not_used')
}

fn (e TestShutdownLogicExecutor) dispatch_mcp(mut app executor.AppFacade, req transport.WorkerMcpDispatchRequest) !transport.WorkerMcpDispatchResponse {
	_ = e
	_ = app
	_ = req
	return error('not_used')
}

fn (e TestShutdownLogicExecutor) dispatch_websocket_upstream(mut app executor.AppFacade, req transport.WorkerWebSocketUpstreamDispatchRequest) !transport.WorkerWebSocketUpstreamDispatchResponse {
	_ = e
	_ = app
	_ = req
	return error('not_used')
}

fn (e TestShutdownLogicExecutor) dispatch_websocket_event(mut app executor.AppFacade, frame transport.WorkerWebSocketFrame) !transport.WorkerWebSocketDispatchResponse {
	_ = e
	_ = app
	_ = frame
	return error('not_used')
}

fn test_load_vhttpd_config_parses_executor_and_vjsx_sections() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_executor_config_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	config_file := os.join_path(temp_dir, 'vhttpd.toml')
	os.write_file(config_file, '
[executor]
kind = "vjsx"

[vjsx]
app_entry = "\${env.VHTTPD_VJSX_ENTRY:-/tmp/app.mts}"
module_root = "\${env.VHTTPD_VJSX_ROOT:-/tmp}"
build_root = "\${env.VHTTPD_VJSX_BUILD_ROOT:-/tmp/vjsx-cache}"
runtime_profile = "node"
thread_count = 3
') or {
		panic(err)
	}
	defer {
		os.rm(config_file) or {}
	}
	cfg := config.load_vhttpd_config(['--config', config_file]) or { panic(err) }
	assert cfg.executor.kind == 'vjsx'
	assert cfg.vjsx.app_entry == '/tmp/app.mts'
	assert cfg.vjsx.module_root == '/tmp'
	assert cfg.vjsx.build_root == '/tmp/vjsx-cache'
	assert cfg.vjsx.runtime_profile == 'node'
	assert cfg.vjsx.thread_count == 3
}

fn test_load_vhttpd_config_supports_https_certificate_config() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_https_config_test')
	config_dir := os.join_path(temp_dir, 'config')
	os.mkdir_all(config_dir) or { panic(err) }
	config_file := os.join_path(config_dir, 'vhttpd.toml')
	os.write_file(config_file, '
[paths]
root = ".."

[server]
host = "127.0.0.1"
port = 18443

[server.ssl]
enabled = true
cert = "certs/server.crt"
cert_key = "certs/server.key"
') or {
		panic(err)
	}
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	cfg := config.load_vhttpd_config(['--config', config_file]) or { panic(err) }
	assert cfg.server.ssl.enabled
	assert cfg.server.ssl.cert == os.join_path(temp_dir, 'certs', 'server.crt')
	assert cfg.server.ssl.cert_key == os.join_path(temp_dir, 'certs', 'server.key')
	runtime_cfg := server_lifecycle.ServerRuntimeConfig.resolve(['--config', config_file], cfg) or {
		panic(err)
	}
	assert runtime_cfg.ssl_enabled
	assert runtime_cfg.ssl_cert == cfg.server.ssl.cert
	assert runtime_cfg.ssl_cert_key == cfg.server.ssl.cert_key

	override_cfg := server_lifecycle.ServerRuntimeConfig.resolve([
		'--config',
		config_file,
		'--ssl-cert',
		'/tmp/override.crt',
		'--ssl-key',
		'/tmp/override.key',
	], cfg) or { panic(err) }
	assert override_cfg.ssl_enabled
	assert override_cfg.ssl_cert == '/tmp/override.crt'
	assert override_cfg.ssl_cert_key == '/tmp/override.key'
}

fn test_server_runtime_config_resolves_listener_from_v2_runtime_plan() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_v2_runtime_listener_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	os.write_file(os.join_path(temp_dir, 'app.mts'), 'export default {}') or { panic(err) }
	config_file := os.join_path(temp_dir, 'vhttpd.toml')
	os.write_file(config_file, '
version = 2

[listeners.web]
protocol = "http"
transport = "tcp"
host = "127.0.0.8"
port = 18444

[listeners.web.tls]
enabled = true
cert = "/tmp/server.crt"
cert_key = "/tmp/server.key"

[engines.vjsx]
kind = "vjsx"
entry = "app.mts"
read_timeout_ms = 1234
restart_backoff_ms = 111
restart_backoff_max_ms = 222
max_requests = 333
queue_capacity = 44
queue_timeout_ms = 55

[adapters.app]
kind = "http-handler"
engine = "engine:vjsx"

[providers.feishu.runtime]
driver = "vjsx"
plugin = "feishu_runtime"
engine = "engine:vjsx"

[providers.feishu.capabilities]
send_message = "feishu.message.send"

[[pipelines]]
id = "site"
ingress = "listener:web"
match.paths = ["*"]
egress = "adapter:app"
') or {
		panic(err)
	}
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	cfg := config.load_vhttpd_config(['--config', config_file]) or { panic(err) }
	runtime_cfg := server_lifecycle.ServerRuntimeConfig.resolve(['--config', config_file], cfg) or {
		panic(err)
	}
	assert runtime_cfg.plan.source.schema_version == 2
	assert !runtime_cfg.plan.source.compatibility
	assert runtime_cfg.plan_listener_id == 'web'
	assert runtime_cfg.host == '127.0.0.8'
	assert runtime_cfg.port == 18444
	assert runtime_cfg.ssl_enabled
	assert runtime_cfg.ssl_cert == '/tmp/server.crt'
	assert runtime_cfg.ssl_cert_key == '/tmp/server.key'
	assert runtime_cfg.app_build_cfg.worker_read_timeout_ms == 1234
	assert runtime_cfg.app_build_cfg.worker_restart_backoff_ms == 111
	assert runtime_cfg.app_build_cfg.worker_restart_backoff_max_ms == 222
	assert runtime_cfg.app_build_cfg.worker_max_requests == 333
	assert runtime_cfg.app_build_cfg.worker_queue_capacity == 44
	assert runtime_cfg.app_build_cfg.worker_queue_timeout_ms == 55
	assert runtime_cfg.plan.providers['feishu'].driver == 'vjsx'
	assert runtime_cfg.plan.providers['feishu'].plugin == 'feishu_runtime'
	assert runtime_cfg.plan.providers['feishu'].engine?.str() == 'engine:vjsx'
	assert runtime_cfg.plan.providers['feishu'].capabilities['send_message'] == 'feishu.message.send'
}

fn test_runtime_timezone_prefers_v2_runtime_plan() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_v2_timezone_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	config_file := os.join_path(temp_dir, 'vhttpd.toml')
	os.write_file(config_file, '
version = 2

[server]
timezone = "UTC"

[listeners.web]
protocol = "http"
transport = "tcp"
host = "127.0.0.1"
port = 18445

[[pipelines]]
id = "site"
ingress = "listener:web"
match.paths = ["*"]
egress = "terminal:response"
') or {
		panic(err)
	}
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	mut cfg := config.load_vhttpd_config(['--config', config_file]) or { panic(err) }
	cfg.runtime.timezone = 'Asia/Shanghai'
	assert runtime_timezone_from_plan_or_config(['--config', config_file], cfg) == 'UTC'
}

fn test_v2_runtime_plan_listeners_drive_multi_server_bindings() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_v2_multi_listener_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_a := os.join_path(temp_dir, 'app-a.mts')
	app_b := os.join_path(temp_dir, 'app-b.mts')
	os.write_file(app_a,
		'export default { async handle() { return { status: 200, body: "a" }; } };') or {
		panic(err)
	}
	os.write_file(app_b,
		'export default { async handle() { return { status: 200, body: "b" }; } };') or {
		panic(err)
	}
	config_file := os.join_path(temp_dir, 'vhttpd.toml')
	os.write_file(config_file, '
version = 2

[server]
pid_file = "${temp_dir}/vhttpd.pid"

[observability]
event_log = "${temp_dir}/events.ndjson"

[listeners.web_a]
protocol = "http"
transport = "tcp"
host = "127.0.0.11"
port = 18451

[listeners.web_b]
protocol = "http"
transport = "tcp"
host = "127.0.0.12"
port = 18452

[engines.app_a]
kind = "vjsx"
entry = "${app_a}"

[engines.app_b]
kind = "vjsx"
entry = "${app_b}"

[adapters.app_a]
kind = "http-handler"
engine = "engine:app_a"

[adapters.app_b]
kind = "http-handler"
engine = "engine:app_b"

[[pipelines]]
id = "web_a_fallback"
ingress = "listener:web_a"
match.paths = ["*"]
egress = "adapter:app_a"

[[pipelines]]
id = "web_b_fallback"
ingress = "listener:web_b"
match.paths = ["*"]
egress = "adapter:app_b"
') or {
		panic(err)
	}
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	cfg := config.load_vhttpd_config(['--config', config_file]) or { panic(err) }
	assert !cfg.uses_multi_listener()
	assert should_run_multi_server(['--config', config_file], cfg)
	multi_cfg := server_lifecycle.resolve_multi_server_runtime_config(['--config', config_file,
		'--admin-port', '19992'], cfg) or { panic(err) }
	assert !multi_cfg.single_mode
	assert multi_cfg.listeners.len == 2
	assert multi_cfg.listeners[0].id == 'web_a'
	assert multi_cfg.listeners[0].runtime_cfg.host == '127.0.0.11'
	assert multi_cfg.listeners[0].runtime_cfg.port == 18451
	assert multi_cfg.listeners[0].runtime_cfg.plan_listener_id == 'web_a'
	assert multi_cfg.listeners[0].runtime_cfg.executor_plan.executor.kind() == 'vjsx'
	assert multi_cfg.listeners[0].runtime_cfg.admin_enabled
	assert multi_cfg.listeners[0].runtime_cfg.admin_port == 19992
	assert multi_cfg.listeners[1].id == 'web_b'
	assert multi_cfg.listeners[1].runtime_cfg.host == '127.0.0.12'
	assert multi_cfg.listeners[1].runtime_cfg.port == 18452
	assert multi_cfg.listeners[1].runtime_cfg.plan_listener_id == 'web_b'
	assert multi_cfg.listeners[1].runtime_cfg.executor_plan.executor.kind() == 'vjsx'
	assert !multi_cfg.listeners[1].runtime_cfg.admin_enabled
}

fn test_websocket_relay_listeners_share_matching_http_relay_delivery_app() {
	plan := runtime_plan.RuntimePlan{
		listeners: {
			'web_a':   runtime_plan.ListenerPlan{
				id:       'web_a'
				protocol: 'http'
			}
			'web_b':   runtime_plan.ListenerPlan{
				id:       'web_b'
				protocol: 'http'
			}
			'relay_a': runtime_plan.ListenerPlan{
				id:       'relay_a'
				protocol: 'websocket'
			}
			'relay_b': runtime_plan.ListenerPlan{
				id:       'relay_b'
				protocol: 'websocket'
			}
		}
		adapters:  {
			'relay_a': runtime_plan.AdapterPlan{
				id:      'relay_a'
				kind:    'relay-delivery'
				options: runtime_plan.PlanOptions{
					strings: {
						'target': 'relay:edge_a'
					}
				}
			}
			'relay_b': runtime_plan.AdapterPlan{
				id:      'relay_b'
				kind:    'relay-delivery'
				options: runtime_plan.PlanOptions{
					strings: {
						'target': 'relay:edge_b'
					}
				}
			}
		}
		pipelines: [
			runtime_plan.PipelinePlan{
				id:      'web_a/relay'
				ingress: runtime_plan.ResourceRef{
					domain: .listener
					id:     'web_a'
				}
				egress:  runtime_plan.ResourceRef{
					domain: .adapter
					id:     'relay_a'
				}
			},
			runtime_plan.PipelinePlan{
				id:      'web_b/relay'
				ingress: runtime_plan.ResourceRef{
					domain: .listener
					id:     'web_b'
				}
				egress:  runtime_plan.ResourceRef{
					domain: .adapter
					id:     'relay_b'
				}
			},
		]
		relays:    {
			'edge_a': runtime_plan.RelayPlan{
				id:      'edge_a'
				mode:    'hub'
				carrier: 'websocket'
				ingress: runtime_plan.ResourceRef{
					domain: .listener
					id:     'relay_a'
				}
			}
			'edge_b': runtime_plan.RelayPlan{
				id:      'edge_b'
				mode:    'hub'
				carrier: 'websocket'
				ingress: runtime_plan.ResourceRef{
					domain: .listener
					id:     'relay_b'
				}
			}
		}
	}
	ids := ['web_a', 'web_b', 'relay_a', 'relay_b']
	mut targets := []server_lifecycle.ListenerRuntimeBinding{}
	for id in ids {
		targets << server_lifecycle.ListenerRuntimeBinding{id: id, runtime_cfg: server_runtime_config_fixture_for_listener(plan, id)}
	}
	bindings := build_multi_server_apps(server_lifecycle.MultiServerRuntimeConfig{listeners: targets})
	defer { for binding in unique_app_runtime_bindings(bindings.map(RuntimeShutdownBinding{app: it.app, cfg: it.listener.runtime_cfg})) {
		mut app := binding.app
		shutdown_app_runtime(mut app, binding.cfg)
	} }
	assert bindings[0].app != bindings[1].app
	assert bindings[2].app == bindings[0].app
	assert bindings[3].app == bindings[1].app
}

fn server_runtime_config_fixture_for_listener(plan runtime_plan.RuntimePlan, listener_id string) server_lifecycle.ServerRuntimeConfig {
	return server_lifecycle.ServerRuntimeConfig{
		plan:             plan
		plan_listener_id: listener_id
		app_build_cfg: server_lifecycle.AppRuntimeBuildConfig{plan_listener_id: listener_id}
		executor_plan:    executor.LogicExecutorRuntimePlan{
			executor:  executor.DisabledLogicExecutor{}
			lifecycle: executor.disabled_executor_lifecycle()
		}
	}
}

fn test_load_vhttpd_config_supports_route_cache_control() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_route_cache_control_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	config_file := os.join_path(temp_dir, 'vhttpd.toml')
	os.write_file(config_file, '
[paths]
root = "."

[[routes]]
match.method = ["GET", "HEAD"]
match.path = ["*.js", "*.css"]
executor = "static"
root = "/public"
cache_control = "public, max-age=31536000, immutable"
response_cache_ttl_ms = 60000
cache_bypass_cookie_patterns = ["session_*"]
cache_ignore_cookie_patterns = ["test_cookie"]
response_headers = { X-Content-Type-Options = "nosniff" }
max_body_bytes = 1048576
required_headers = { X-API-Key = "*" }
denied_query_patterns = { debug = "*" }
upload_dir = "/tmp/uploads"
on_completed = "vjsx:test.upload.completed"
') or {
		panic(err)
	}
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	cfg := config.load_vhttpd_config(['--config', config_file]) or { panic(err) }
	assert cfg.routes.len == 1
	assert cfg.routes[0].match.method == ['GET', 'HEAD']
	assert cfg.routes[0].cache_control == 'public, max-age=31536000, immutable'
	assert cfg.routes[0].response_cache_ttl_ms == 60000
	assert cfg.routes[0].cache_bypass_cookie_patterns == ['session_*']
	assert cfg.routes[0].cache_ignore_cookie_patterns == ['test_cookie']
	assert cfg.routes[0].response_headers['X-Content-Type-Options'] == 'nosniff'
	assert cfg.routes[0].max_body_bytes == 1048576
	assert cfg.routes[0].upload_dir == '/tmp/uploads'
	assert cfg.routes[0].on_completed == 'vjsx:test.upload.completed'
	assert cfg.routes[0].required_headers['X-API-Key'] == '*'
	assert cfg.routes[0].denied_query_patterns['debug'] == '*'
}

fn test_load_vhttpd_config_supports_flat_vjsx_executor_spec() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_flat_vjsx_executor_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	config_file := os.join_path(temp_dir, 'vhttpd.toml')
	os.write_file(config_file, '
[paths]
root = "."

[executors.vjsx]
kind = "vjsx"
app_entry = "./upload-events.mts"
module_root = "."

[[routes]]
match.method = ["POST", "PUT"]
match.path = ["/vhttpd/uploads"]
executor = "upload"
upload_dir = "/tmp/uploads"
on_completed = "vjsx:test.upload.completed"
') or {
		panic(err)
	}
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	cfg := config.load_vhttpd_config(['--config', config_file]) or { panic(err) }
	vjsx_spec := cfg.executors['vjsx'] or { panic('missing vjsx executor') }
	assert vjsx_spec.executor.kind == 'vjsx'
	assert vjsx_spec.vjsx.app_entry == os.join_path(temp_dir, 'upload-events.mts')
	assert vjsx_spec.vjsx.module_root == temp_dir
	assert vjsx_spec.php.app_entry == ''
}

fn test_execute_websocket_dispatch_commands_result_treats_targeted_close_as_hub_command() {
	mut app := App{}
	result := app.execute_websocket_dispatch_commands_result([
		transport.WorkerWebSocketFrame{
			event:     'close'
			id:        'source_conn'
			target_id: 'target_conn'
			code:      1001
			reason:    'Client disconnected'
		},
	])
	assert !result.has_close
	assert result.failures.len == 0
	assert result.close_frame.event == ''
}

fn test_execute_websocket_dispatch_commands_result_keeps_current_socket_close_as_return_close() {
	mut app := App{}
	result := app.execute_websocket_dispatch_commands_result([
		transport.WorkerWebSocketFrame{
			event:  'close'
			id:     'source_conn'
			code:   1000
			reason: 'done'
		},
	])
	assert result.has_close
	assert result.failures.len == 0
	assert result.close_frame.event == 'close'
	assert result.close_frame.id == 'source_conn'
	assert result.close_frame.target_id == ''
}

fn test_load_vhttpd_config_supports_paths_root_and_aliases() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_paths_config_test')
	config_dir := os.join_path(temp_dir, 'config')
	os.mkdir_all(config_dir) or { panic(err) }
	config_file := os.join_path(config_dir, 'vhttpd.toml')
	expected_root := os.abs_path(temp_dir)
	expected_php_app := os.join_path(expected_root, 'apps', 'hello.php')
	expected_vjsx_app := os.join_path(expected_root, 'apps', 'hello.mts')
	expected_vjsx_root := os.join_path(expected_root, 'apps')
	expected_vjsx_build_root := os.join_path(expected_root, 'build-cache')
	expected_vjsx_sig_root := os.join_path(expected_root, 'sig')
	expected_assets_root := os.join_path(expected_root, 'public')
	expected_socket_prefix := os.join_path(expected_root, 'run', 'worker')
	expected_pid := os.join_path(expected_root, 'tmp', 'vhttpd.pid')
	expected_log := os.join_path(expected_root, 'tmp', 'vhttpd.events.ndjson')
	os.write_file(config_file, '
[paths]
root = ".."
php_app = "apps/hello.php"
vjsx_app = "apps/hello.mts"
vjsx_root = "apps"
vjsx_build_root = "build-cache"
vjsx_sig_root = "sig"
assets_root = "public"
socket_prefix = "run/worker"

[files]
pid_file = "tmp/vhttpd.pid"
event_log = "tmp/vhttpd.events.ndjson"

[worker]
socket_prefix = "\${paths.socket_prefix}"

[worker.env]
VHTTPD_APP = "\${paths.php_app}"

[executor]
kind = "vjsx"

[vjsx]
app_entry = "\${paths.vjsx_app}"
module_root = "\${paths.vjsx_root}"
build_root = "\${paths.vjsx_build_root}"
signature_root = "\${paths.vjsx_sig_root}"
signature_include = ["\${paths.vjsx_root}/**/*.mts"]
runtime_profile = "node"
thread_count = 2

[assets]
root = "\${paths.assets_root}"
') or {
		panic(err)
	}
	defer {
		os.rm(config_file) or {}
	}
	cfg := config.load_vhttpd_config(['--config', config_file]) or { panic(err) }
	assert cfg.paths.root == expected_root
	assert cfg.paths.values['php_app'] == expected_php_app
	assert cfg.paths.values['vjsx_app'] == expected_vjsx_app
	assert cfg.paths.values['assets_root'] == expected_assets_root
	assert cfg.files.pid_file == expected_pid
	assert cfg.files.event_log == expected_log
	assert cfg.worker.socket_prefix == expected_socket_prefix
	assert cfg.worker.env['VHTTPD_APP'] == expected_php_app
	assert cfg.vjsx.app_entry == expected_vjsx_app
	assert cfg.vjsx.module_root == expected_vjsx_root
	assert cfg.vjsx.build_root == expected_vjsx_build_root
	assert cfg.vjsx.signature_root == expected_vjsx_sig_root
	assert cfg.vjsx.signature_include[0] == 'apps/**/*.mts'
	assert cfg.assets.root == expected_assets_root
}

fn test_resolve_provider_runtime_settings_supports_pgsql_db_config() {
	mut cfg := config.default_vhttpd_config()
	cfg.db.enabled = true
	cfg.db.driver = 'pgsql'
	cfg.db.socket = '/tmp/vhttpd-db-pg.sock'
	cfg.db.pool_name = 'analytics'
	cfg.db.pgsql.host = '127.0.0.1'
	cfg.db.pgsql.port = 5433
	cfg.db.pgsql.username = 'postgres'
	cfg.db.pgsql.password = 'secret'
	cfg.db.pgsql.database = 'appdb'
	cfg.db.pgsql.pool_size = 9
	settings := provider.ProviderRuntimeSettings.resolve([]string{}, cfg)
	assert settings.db.enabled
	assert settings.db.driver == 'pgsql'
	assert settings.db.socket == '/tmp/vhttpd-db-pg.sock'
	assert settings.db.pool_name == 'analytics'
	assert settings.db.host == '127.0.0.1'
	assert settings.db.port == 5433
	assert settings.db.username == 'postgres'
	assert settings.db.password == 'secret'
	assert settings.db.database == 'appdb'
	assert settings.db.pool_size == 9
}

fn test_resolve_provider_runtime_settings_supports_mysql_idle_ping() {
	mut cfg := config.default_vhttpd_config()
	cfg.db.enabled = true
	cfg.db.driver = 'mysql'
	cfg.db.mysql.host = '127.0.0.1'
	cfg.db.mysql.port = 3307
	cfg.db.mysql.username = 'root'
	cfg.db.mysql.password = 'secret'
	cfg.db.mysql.database = 'wordpress'
	cfg.db.mysql.pool_size = 7
	cfg.db.mysql.idle_ping_ms = 300000
	cfg.db.mysql.init_sql = ['SET SESSION time_zone = "+00:00"']
	settings := provider.ProviderRuntimeSettings.resolve([]string{}, cfg)
	assert settings.db.enabled
	assert settings.db.driver == 'mysql'
	assert settings.db.host == '127.0.0.1'
	assert settings.db.port == 3307
	assert settings.db.username == 'root'
	assert settings.db.password == 'secret'
	assert settings.db.database == 'wordpress'
	assert settings.db.pool_size == 7
	assert settings.db.idle_ping_ms == 300000
	assert settings.db.init_sql == ['SET SESSION time_zone = "+00:00"']
}

fn test_load_vhttpd_config_supports_bridge_config() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_bridge_toml_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	config_file := os.join_path(temp_dir, 'vhttpd.toml')
	os.write_file(config_file, '
[feishu.bridge]
enabled = true
ws_url = "wss://bridge.example/ws"
client_id = "local-main"
token = "bridge-secret"
target_id = "remote-main"
') or {
		panic(err)
	}
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	cfg := config.load_vhttpd_config(['--config', config_file]) or { panic(err) }
	assert cfg.feishu.bridge.enabled
	assert cfg.feishu.bridge.ws_url == 'wss://bridge.example/ws'
	assert cfg.feishu.bridge.client_id == 'local-main'
	assert cfg.feishu.bridge.token == 'bridge-secret'
	assert cfg.feishu.bridge.target_id == 'remote-main'
}

fn test_resolve_provider_runtime_settings_supports_bridge_config() {
	mut cfg := config.default_vhttpd_config()
	cfg.feishu.bridge.enabled = true
	cfg.feishu.bridge.ws_url = 'wss://bridge.example/ws'
	cfg.feishu.bridge.client_id = 'local-main'
	cfg.feishu.bridge.token = 'bridge-secret'
	cfg.feishu.bridge.target_id = 'remote-main'
	settings := provider.ProviderRuntimeSettings.resolve([]string{}, cfg)
	assert settings.bridge.enabled
	assert settings.bridge.ws_url == 'wss://bridge.example/ws'
	assert settings.bridge.client_id == 'local-main'
	assert settings.bridge.token == 'bridge-secret'
	assert settings.bridge.target_id == 'remote-main'
}

fn test_load_vhttpd_config_supports_multi_listener_sites() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_multi_listener_toml_test')
	config_dir := os.join_path(temp_dir, 'config')
	project_a_dir := os.join_path(temp_dir, 'project-a')
	project_b_dir := os.join_path(temp_dir, 'project-b')
	os.mkdir_all(config_dir) or { panic(err) }
	os.mkdir_all(project_a_dir) or { panic(err) }
	os.mkdir_all(project_b_dir) or { panic(err) }
	config_file := os.join_path(config_dir, 'vhttpd.toml')
	php_worker := os.join_path(project_a_dir, 'php-worker.php')
	php_app := os.join_path(project_a_dir, 'app.php')
	vjsx_app := os.join_path(project_b_dir, 'app.mts')
	os.write_file(php_worker, '<?php echo "worker";') or { panic(err) }
	os.write_file(php_app, '<?php echo "app";') or { panic(err) }
	os.write_file(vjsx_app,
		'export default { async handle() { return { status: 200, body: "ok" }; } };') or {
		panic(err)
	}
	os.write_file(config_file, '
[paths]
root = ".."
project_a_root = "project-a"
project_b_root = "project-b"
project_a_php_worker = "\${paths.project_a_root}/php-worker.php"
project_a_php_app = "\${paths.project_a_root}/app.php"
project_b_vjsx_app = "\${paths.project_b_root}/app.mts"

[files]
pid_file = "run/vhttpd.pid"
event_log = "logs/vhttpd.events.ndjson"

[assets]
enabled = true
prefix = "/assets"
root = "public"

[codex]
enabled = true
model = "gpt-5.4"

[listeners.project_a]
host = "127.0.0.1"
port = 18081
site = "project_a"

[listeners.project_b]
host = "127.0.0.1"
port = 18082
site = "project_b"

[sites.project_a]
project_root = "\${paths.project_a_root}"
executor = "php"
php.worker_entry = "\${paths.project_a_php_worker}"
php.app_entry = "\${paths.project_a_php_app}"

[sites.project_b]
project_root = "\${paths.project_b_root}"
executor = "vjsx"
vjsx.app_entry = "\${paths.project_b_vjsx_app}"
vjsx.module_root = "\${paths.project_b_root}"
vjsx.runtime_profile = "node"
vjsx.thread_count = 2
') or {
		panic(err)
	}
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	cfg := config.load_vhttpd_config(['--config', config_file]) or { panic(err) }
	assert cfg.listeners.len == 2
	assert cfg.sites.len == 2
	assert cfg.listeners['project_a'].site == 'project_a'
	assert cfg.listeners['project_b'].port == 18082
	assert cfg.assets.enabled
	assert cfg.assets.root == os.join_path(temp_dir, 'public')
	assert cfg.codex.enabled
	assert cfg.codex.model == 'gpt-5.4'
	multi_cfg := server_lifecycle.resolve_multi_server_runtime_config([]string{}, cfg) or {
		panic(err)
	}
	assert multi_cfg.listeners.len == 2
	assert multi_cfg.listeners[0].site_cfg.paths.root == project_a_dir
	assert multi_cfg.listeners[0].site_cfg.php.worker_entry == php_worker
	assert multi_cfg.listeners[0].site_cfg.php.app_entry == php_app
	assert multi_cfg.listeners[1].site_cfg.vjsx.app_entry == vjsx_app
	assert multi_cfg.listeners[1].site_cfg.vjsx.module_root == project_b_dir
}

fn test_load_vhttpd_config_supports_site_executor_shorthand() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_site_executor_shorthand_test')
	config_dir := os.join_path(temp_dir, 'config')
	os.mkdir_all(config_dir) or { panic(err) }
	config_file := os.join_path(config_dir, 'vhttpd.toml')
	os.write_file(config_file, '
[listeners.demo]
host = "127.0.0.1"
port = 19881
site = "demo"

[sites.demo]
project_root = "."
executor = "vjsx"
') or {
		panic(err)
	}
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	cfg := config.load_vhttpd_config(['--config', config_file]) or { panic(err) }
	assert cfg.sites['demo'].executor.kind == 'vjsx'
}

fn test_load_vhttpd_config_supports_site_host_port_shorthand() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_site_host_port_shorthand_test')
	config_dir := os.join_path(temp_dir, 'config')
	project_dir := os.join_path(temp_dir, 'project')
	os.mkdir_all(config_dir) or { panic(err) }
	os.mkdir_all(project_dir) or { panic(err) }
	config_file := os.join_path(config_dir, 'vhttpd.toml')
	app_file := os.join_path(project_dir, 'app.mts')
	os.write_file(app_file,
		'export default { async handle() { return { status: 200, body: "ok" }; } };') or {
		panic(err)
	}
	os.write_file(config_file, '
[paths]
root = ".."
project_root = "project"
app_entry = "project/app.mts"

[sites.demo]
host = "127.0.0.1"
port = 19883
root = "\${paths.project_root}"
executor = "vjsx"
app = "\${paths.app_entry}"
vjsx.runtime_profile = "node"
') or {
		panic(err)
	}
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	cfg := config.load_vhttpd_config(['--config', config_file]) or { panic(err) }
	assert cfg.listeners.len == 0
	assert cfg.sites['demo'].host == '127.0.0.1'
	assert cfg.sites['demo'].port == 19883
	multi_cfg := server_lifecycle.resolve_multi_server_runtime_config([]string{}, cfg) or {
		panic(err)
	}
	assert multi_cfg.listeners.len == 1
	assert multi_cfg.listeners[0].id == 'demo'
	assert multi_cfg.listeners[0].site_id == 'demo'
	assert multi_cfg.listeners[0].runtime_cfg.host == '127.0.0.1'
	assert multi_cfg.listeners[0].runtime_cfg.port == 19883
	assert multi_cfg.listeners[0].runtime_cfg.executor_plan.executor.kind() == 'vjsx'
	assert multi_cfg.listeners[0].site_cfg.vjsx.app_entry == app_file
	assert multi_cfg.listeners[0].site_cfg.vjsx.module_root == project_dir
}

fn test_load_vhttpd_config_supports_site_root_alias() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_site_root_alias_test')
	config_dir := os.join_path(temp_dir, 'config')
	project_dir := os.join_path(temp_dir, 'project')
	os.mkdir_all(config_dir) or { panic(err) }
	os.mkdir_all(project_dir) or { panic(err) }
	config_file := os.join_path(config_dir, 'vhttpd.toml')
	app_file := os.join_path(project_dir, 'app.mts')
	os.write_file(app_file,
		'export default { async handle() { return { status: 200, body: "ok" }; } };') or {
		panic(err)
	}
	os.write_file(config_file, '
[paths]
root = ".."
site_root = "project"
site_app = "project/app.mts"

[sites.demo]
host = "127.0.0.1"
port = 19884
root = "\${paths.site_root}"
executor = "vjsx"
app = "\${paths.site_app}"
') or {
		panic(err)
	}
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	cfg := config.load_vhttpd_config(['--config', config_file]) or { panic(err) }
	assert cfg.sites['demo'].project_root == '\${paths.site_root}'
	multi_cfg := server_lifecycle.resolve_multi_server_runtime_config([]string{}, cfg) or {
		panic(err)
	}
	assert multi_cfg.listeners.len == 1
	assert multi_cfg.listeners[0].site_cfg.paths.root == project_dir
	assert multi_cfg.listeners[0].site_cfg.vjsx.app_entry == app_file
}

fn test_resolve_multi_server_runtime_config_keeps_global_path_aliases_stable_when_site_root_is_set() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_site_root_global_paths_stable_test')
	config_dir := os.join_path(temp_dir, 'config')
	project_dir := os.join_path(temp_dir, 'project')
	build_dir := os.join_path(temp_dir, 'tmp', 'vjsx-build')
	os.mkdir_all(config_dir) or { panic(err) }
	os.mkdir_all(project_dir) or { panic(err) }
	os.mkdir_all(build_dir) or { panic(err) }
	config_file := os.join_path(config_dir, 'vhttpd.toml')
	app_file := os.join_path(project_dir, 'app.mts')
	os.write_file(app_file,
		'export default { async handle() { return { status: 200, body: "ok" }; } };') or {
		panic(err)
	}
	os.write_file(config_file, '
[paths]
root = ".."
vjsx_app = "project/app.mts"
vjsx_build_root = "tmp/vjsx-build"

[sites.demo]
host = "127.0.0.1"
port = 19885
root = "project"
executor = "vjsx"
app = "\${paths.vjsx_app}"
vjsx.build_root = "\${paths.vjsx_build_root}"
') or {
		panic(err)
	}
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	cfg := config.load_vhttpd_config(['--config', config_file]) or { panic(err) }
	multi_cfg := server_lifecycle.resolve_multi_server_runtime_config([]string{}, cfg) or {
		panic(err)
	}
	assert multi_cfg.listeners.len == 1
	assert multi_cfg.listeners[0].site_cfg.paths.root == project_dir
	assert multi_cfg.listeners[0].site_cfg.vjsx.app_entry == app_file
	assert multi_cfg.listeners[0].site_cfg.vjsx.module_root == project_dir
	assert multi_cfg.listeners[0].site_cfg.vjsx.build_root == build_dir
}

fn test_resolve_multi_server_runtime_config_does_not_double_prefix_site_root_for_global_app_alias() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_site_root_double_prefix_test')
	config_dir := os.join_path(temp_dir, 'config')
	project_dir := os.join_path(temp_dir, 'examples', 'paseo-relay')
	build_dir := os.join_path(temp_dir, 'tmp', 'paseo-relay-vjsx-build')
	os.mkdir_all(config_dir) or { panic(err) }
	os.mkdir_all(project_dir) or { panic(err) }
	os.mkdir_all(build_dir) or { panic(err) }
	config_file := os.join_path(config_dir, 'vhttpd.toml')
	app_file := os.join_path(project_dir, 'app.mts')
	os.write_file(app_file,
		'export default { async handle() { return { status: 200, body: "ok" }; } };') or {
		panic(err)
	}
	os.write_file(config_file, '
[paths]
root = ".."
vjsx_app = "examples/paseo-relay/app.mts"
vjsx_build_root = "tmp/paseo-relay-vjsx-build"

[sites.paseo_relay]
host = "127.0.0.1"
port = 19901
root = "examples/paseo-relay"
executor = "vjsx"
app = "\${paths.vjsx_app}"
vjsx.build_root = "\${paths.vjsx_build_root}"
') or {
		panic(err)
	}
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	cfg := config.load_vhttpd_config(['--config', config_file]) or { panic(err) }
	multi_cfg := server_lifecycle.resolve_multi_server_runtime_config([]string{}, cfg) or {
		panic(err)
	}
	assert multi_cfg.listeners.len == 1
	assert multi_cfg.listeners[0].site_cfg.paths.root == project_dir
	assert multi_cfg.listeners[0].site_cfg.vjsx.app_entry == app_file
	assert multi_cfg.listeners[0].site_cfg.vjsx.module_root == project_dir
	assert multi_cfg.listeners[0].site_cfg.vjsx.build_root == build_dir
}

fn test_site_config_as_vhttpd_config_defaults_vjsx_module_root_to_site_root() {
	cfg := config.default_vhttpd_config().with_site(config.SiteConfig{
		project_root: '/tmp/site-root'
		executor:     config.ExecutorConfig{
			kind: 'vjsx'
		}
		vjsx:         config.VjsxConfig{
			app_entry: './app.mts'
		}
	})
	assert cfg.paths.root == '/tmp/site-root'
	assert cfg.vjsx.module_root == '/tmp/site-root'
}

fn test_site_config_as_vhttpd_config_routes_app_alias_to_vjsx() {
	cfg := config.default_vhttpd_config().with_site(config.SiteConfig{
		project_root: '/tmp/site-root'
		executor:     config.ExecutorConfig{
			kind: 'vjsx'
		}
		app:          './app.mts'
	})
	assert cfg.vjsx.app_entry == './app.mts'
	assert cfg.php.app_entry == ''
}

fn test_site_config_as_vhttpd_config_routes_app_alias_to_php() {
	cfg := config.default_vhttpd_config().with_site(config.SiteConfig{
		project_root: '/tmp/site-root'
		executor:     config.ExecutorConfig{
			kind: 'php'
		}
		app:          './app.php'
	})
	assert cfg.php.app_entry == './app.php'
	assert cfg.vjsx.app_entry == ''
}

fn test_site_config_as_vhttpd_config_routes_worker_entry_alias_to_php() {
	cfg := config.default_vhttpd_config().with_site(config.SiteConfig{
		project_root: '/tmp/site-root'
		executor:     config.ExecutorConfig{
			kind: 'php'
		}
		worker_entry: './php-worker'
	})
	assert cfg.php.worker_entry == './php-worker'
}

fn test_site_config_as_vhttpd_config_infers_executor_from_app_alias() {
	php_cfg := config.default_vhttpd_config().with_site(config.SiteConfig{
		project_root: '/tmp/site-root'
		app:          './app.php'
	})
	assert php_cfg.executor.kind == 'php'
	assert php_cfg.php.app_entry == './app.php'
	vjsx_cfg := config.default_vhttpd_config().with_site(config.SiteConfig{
		project_root: '/tmp/site-root'
		app:          './app.mts'
	})
	assert vjsx_cfg.executor.kind == 'vjsx'
	assert vjsx_cfg.vjsx.app_entry == './app.mts'
}

fn test_load_vhttpd_config_supports_merged_site_worker_and_php_tables() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_site_merged_tables_test')
	config_dir := os.join_path(temp_dir, 'config')
	php_worker_dir := os.join_path(temp_dir, 'config', 'php', 'package', 'bin')
	examples_dir := os.join_path(temp_dir, 'config', 'examples')
	os.mkdir_all(config_dir) or { panic(err) }
	os.mkdir_all(php_worker_dir) or { panic(err) }
	os.mkdir_all(examples_dir) or { panic(err) }
	config_file := os.join_path(config_dir, 'vhttpd.toml')
	php_worker := os.join_path(php_worker_dir, 'php-worker')
	php_app := os.join_path(examples_dir, 'hello-app.php')
	os.write_file(php_worker, '#!/usr/bin/env php') or { panic(err) }
	os.write_file(php_app, '<?php echo "hello";') or { panic(err) }
	os.write_file(config_file, '
[listeners.demo]
host = "127.0.0.1"
port = 19881
site = "demo"

[sites.demo]
project_root = "."
executor = "php"
worker.entry = "php/package/bin/php-worker"
worker.autostart = true
worker.pool_size = 2
worker.socket_prefix = "tmp/demo-worker"
php.bin = "php"
app = "examples/hello-app.php"
') or {
		panic(err)
	}
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	cfg := config.load_vhttpd_config(['--config', config_file]) or { panic(err) }
	assert cfg.sites['demo'].executor.kind == 'php'
	assert cfg.sites['demo'].worker.autostart
	assert cfg.sites['demo'].worker.pool_size == 2
	assert cfg.sites['demo'].worker.socket_prefix == 'tmp/demo-worker'
	assert cfg.sites['demo'].php.bin == 'php'
	multi_cfg := server_lifecycle.resolve_multi_server_runtime_config([]string{}, cfg) or {
		panic(err)
	}
	assert multi_cfg.listeners.len == 1
	assert multi_cfg.listeners[0].site_cfg.worker.socket_prefix == os.join_path(config_dir, 'tmp',
		'demo-worker')
	assert multi_cfg.listeners[0].site_cfg.site.document_root == config_dir
	assert multi_cfg.listeners[0].site_cfg.worker.env['DOCUMENT_ROOT'] == config_dir
	assert multi_cfg.listeners[0].site_cfg.php.worker_entry == php_worker
	assert multi_cfg.listeners[0].site_cfg.php.app_entry == php_app
}

fn test_load_vhttpd_config_parses_php_section_and_resolves_paths() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_php_config_test')
	config_dir := os.join_path(temp_dir, 'config')
	os.mkdir_all(config_dir) or { panic(err) }
	config_file := os.join_path(config_dir, 'vhttpd.toml')
	expected_root := os.abs_path(temp_dir)
	expected_worker_entry := os.join_path(expected_root, 'php', 'package', 'bin', 'php-worker')
	expected_app_entry := os.join_path(expected_root, 'apps', 'hello.php')
	expected_ext_a := os.join_path(expected_root, 'ext', 'a.so')
	expected_ext_b := '/tmp/custom-b.so'
	os.write_file(config_file, '
[paths]
root = ".."
php_worker = "php/package/bin/php-worker"
php_app = "apps/hello.php"
ext_a = "ext/a.so"

[executor]
kind = "php"

[php]
bin = "php"
worker_entry = "\${paths.php_worker}"
app_entry = "\${paths.php_app}"
extensions = ["\${paths.ext_a}", "/tmp/custom-b.so"]
args = ["-d", "memory_limit=512M"]
') or {
		panic(err)
	}
	defer {
		os.rm(config_file) or {}
	}
	cfg := config.load_vhttpd_config(['--config', config_file]) or { panic(err) }
	assert cfg.paths.root == expected_root
	assert cfg.php.bin == 'php'
	assert cfg.php.worker_entry == expected_worker_entry
	assert cfg.php.app_entry == expected_app_entry
	assert cfg.php.extensions.len == 2
	assert cfg.php.extensions[0] == expected_ext_a
	assert cfg.php.extensions[1] == expected_ext_b
	assert cfg.php.args.len == 2
	assert cfg.php.args[0] == '-d'
	assert cfg.php.args[1] == 'memory_limit=512M'
}

fn test_load_vhttpd_config_normalizes_single_site_named_executors() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_site_php_policy_test')
	config_dir := os.join_path(temp_dir, 'config')
	os.mkdir_all(config_dir) or { panic(err) }
	config_file := os.join_path(config_dir, 'vhttpd.toml')
	os.write_file(config_file, '
[site]
name = "wordpress"
root = ".."
index = "index.php"
default_executor = "php"

[executors.php]
kind = "php"
worker_entry = "./vendor/bin/vphp-worker"
app_entry = "./app.php"
deny_php = ["/wp-config.php", "/wp-includes/*"]
compat_php = ["/wp-admin/*", "/xmlrpc.php"]

[executors.php.worker]
pool_size = 3

[executors.php-cgi]
kind = "php-cgi"
bin = "php-cgi"

[executors.php-cgi.worker]
pool_size = 2

[[routes]]
match.path = ["/index.php"]
match.query = { rest_route = "*" }
executor = "php-cgi"
') or {
		panic(err)
	}
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	cfg := config.load_vhttpd_config(['--config', config_file]) or { panic(err) }
	assert cfg.paths.root == os.abs_path(config_dir)
	assert cfg.site.document_root == os.abs_path(temp_dir)
	assert cfg.worker.env['DOCUMENT_ROOT'] == os.abs_path(temp_dir)
	assert cfg.server.index == 'index.php'
	assert cfg.default_site_id() == 'wordpress'
	assert cfg.executor.kind == 'php'
	assert cfg.worker.pool_size == 3
	assert cfg.php.worker_entry == os.join_path(config_dir, 'vendor', 'bin', 'vphp-worker')
	assert cfg.php.app_entry == os.join_path(config_dir, 'app.php')
	assert cfg.php_site.deny_php == ['/wp-config.php', '/wp-includes/*']
	assert cfg.php_site.compat_php == ['/wp-admin/*', '/xmlrpc.php']
	assert cfg.executors['php-cgi'].executor.kind == 'php-cgi'
	assert cfg.executors['php-cgi'].worker.pool_size == 2
	assert cfg.executors['php-cgi'].php.bin == 'php-cgi'
	assert cfg.routes.len == 1
	assert cfg.routes[0].executor == 'php-cgi'
	assert cfg.routes[0].match.query['rest_route'] == '*'
	canonical_sites := cfg.canonical_sites()
	assert canonical_sites.len == 1
	assert 'wordpress' in canonical_sites
	assert canonical_sites['wordpress'].executors.len == 2
	routes := config.expand_php_site_routes(cfg)
	assert routes.len == 4
	assert routes[0].match.path == ['/wp-config.php']
	assert routes[1].match.path_regexp == '^/wp-includes/.*\\.php$'
	assert routes[2].executor == 'php-cgi'
	assert routes[2].match.query['rest_route'] == '*'
	assert routes[3].executor == 'php-cgi'
	assert routes[3].match.path == ['/wp-admin/*', '/xmlrpc.php']
}

fn test_load_vhttpd_config_does_not_accept_removed_php_policy_forms() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_removed_php_policy_forms_test')
	config_dir := os.join_path(temp_dir, 'config')
	os.mkdir_all(config_dir) or { panic(err) }
	config_file := os.join_path(config_dir, 'vhttpd.toml')
	os.write_file(config_file, '
[site]
default_executor = "php"

[php]
deny_php = ["/wp-config.php"]
compat_php = ["/wp-login.php"]

[site.php]
deny_php = ["/wp-load.php"]

[executors.php]
kind = "php"

[executors.php.php]
worker_entry = "./vendor/bin/vphp-worker"
app_entry = "./app.php"
') or {
		panic(err)
	}
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	cfg := config.load_vhttpd_config(['--config', config_file]) or { panic(err) }
	assert cfg.php_site.deny_php.len == 0
	assert cfg.php_site.compat_php.len == 0
	assert cfg.php.worker_entry == ''
	assert cfg.php.app_entry == ''
}

fn test_load_vhttpd_config_parses_multisite_named_executors() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_multisite_named_executors_test')
	config_dir := os.join_path(temp_dir, 'config')
	php_worker_dir := os.join_path(config_dir, 'vendor', 'bin')
	os.mkdir_all(config_dir) or { panic(err) }
	os.mkdir_all(php_worker_dir) or { panic(err) }
	config_file := os.join_path(config_dir, 'vhttpd.toml')
	os.write_file(os.join_path(php_worker_dir, 'vphp-worker'), '#!/usr/bin/env php') or {
		panic(err)
	}
	os.write_file(os.join_path(config_dir, 'app.php'), '<?php echo "app";') or { panic(err) }
	os.write_file(config_file, '
[paths]
root = "."

[sites.wordpress]
project_root = "."
document_root = "../wwwroot/wordpress"
default_executor = "php"
port = 19880
routes = [
  { match = { path = ["/wp-login.php"] }, executor = "php-cgi" }
]

[sites.wordpress.executors.php]
kind = "php"
worker_entry = "./vendor/bin/vphp-worker"
app_entry = "./app.php"
deny_php = ["/wp-config.php"]

[sites.wordpress.executors.php.worker]
pool_size = 4

[sites.wordpress.executors.php-cgi]
kind = "php-cgi"
bin = "php-cgi"

[sites.wordpress.executors.php-cgi.worker]
pool_size = 2
') or {
		panic(err)
	}
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	cfg := config.load_vhttpd_config(['--config', config_file]) or { panic(err) }
	assert cfg.sites.len == 1
	assert cfg.sites['wordpress'].default_executor == 'php'
	assert cfg.sites['wordpress'].executors.len == 2
	assert cfg.sites['wordpress'].executors['php'].worker.pool_size == 4
	assert cfg.sites['wordpress'].executors['php'].php.worker_entry == './vendor/bin/vphp-worker'
	assert cfg.sites['wordpress'].executors['php'].php_site.deny_php == [
		'/wp-config.php',
	]
	assert cfg.sites['wordpress'].executors['php-cgi'].executor.kind == 'php-cgi'
	assert cfg.sites['wordpress'].routes.len == 1
	multi_cfg := server_lifecycle.resolve_multi_server_runtime_config([]string{}, cfg) or {
		panic(err)
	}
	assert !multi_cfg.single_mode
	assert multi_cfg.listeners.len == 1
	assert multi_cfg.listeners[0].site_id == 'wordpress'
	assert multi_cfg.listeners[0].site_cfg.executor.kind == 'php'
	assert multi_cfg.listeners[0].site_cfg.worker.pool_size == 4
	assert multi_cfg.listeners[0].site_cfg.php_site.deny_php == ['/wp-config.php']
	assert multi_cfg.listeners[0].site_cfg.php.worker_entry == os.join_path(config_dir, 'vendor',
		'bin', 'vphp-worker')
	assert multi_cfg.listeners[0].site_cfg.executors['php-cgi'].worker.pool_size == 2
}

fn test_load_vhttpd_config_expands_same_section_paths_short_reference() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_paths_same_section_short_reference_test')
	config_dir := os.join_path(temp_dir, 'config')
	os.mkdir_all(config_dir) or { panic(err) }
	config_file := os.join_path(config_dir, 'vhttpd.toml')
	expected_root := os.abs_path(temp_dir)
	expected_app := os.join_path(expected_root, 'examples', 'paseo-relay', 'app.mts')
	expected_build_root := os.join_path(expected_root, 'tmp', 'paseo-relay-vjsx-build')
	os.write_file(config_file, '
[paths]
root = ".."
vjsx_app = "\${root}/examples/paseo-relay/app.mts"
vjsx_build_root = "\${root}/tmp/paseo-relay-vjsx-build"

[executor]
kind = "vjsx"

[vjsx]
app_entry = "\${paths.vjsx_app}"
build_root = "\${paths.vjsx_build_root}"
') or {
		panic(err)
	}
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	cfg := config.load_vhttpd_config(['--config', config_file]) or { panic(err) }
	assert cfg.paths.root == expected_root
	assert cfg.paths.values['vjsx_app'] == expected_app
	assert cfg.paths.values['vjsx_build_root'] == expected_build_root
	assert cfg.vjsx.app_entry == expected_app
	assert cfg.vjsx.build_root == expected_build_root
}

fn test_load_vhttpd_config_prefers_same_section_variable_over_global_fallback() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_same_section_precedence_test')
	config_dir := os.join_path(temp_dir, 'config')
	os.mkdir_all(config_dir) or { panic(err) }
	config_file := os.join_path(config_dir, 'vhttpd.toml')
	expected_root := '/assets-prefix'
	os.write_file(config_file, '
[assets]
prefix = "/assets-prefix"
root = "\${prefix}"
') or {
		panic(err)
	}
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	cfg := config.load_vhttpd_config(['--config', config_file]) or { panic(err) }
	assert cfg.assets.prefix == expected_root
	assert cfg.assets.root == expected_root
}

fn test_load_vhttpd_config_keeps_absolute_paths_outside_paths_root() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_paths_absolute_config_test')
	config_dir := os.join_path(temp_dir, 'config')
	os.mkdir_all(config_dir) or { panic(err) }
	config_file := os.join_path(config_dir, 'vhttpd.toml')
	expected_root := os.abs_path(temp_dir)
	expected_php_app := '/tmp/vhttpd_absolute_php_app.php'
	expected_socket_prefix := '/tmp/vhttpd_absolute_worker'
	os.write_file(config_file, '
[paths]
root = ".."
php_app = "/tmp/vhttpd_absolute_php_app.php"
socket_prefix = "/tmp/vhttpd_absolute_worker"

[worker]
socket_prefix = "\${paths.socket_prefix}"

[worker.env]
VHTTPD_APP = "\${paths.php_app}"
') or {
		panic(err)
	}
	defer {
		os.rm(config_file) or {}
	}
	cfg := config.load_vhttpd_config(['--config', config_file]) or { panic(err) }
	assert cfg.paths.root == expected_root
	assert cfg.paths.values['php_app'] == expected_php_app
	assert cfg.paths.values['socket_prefix'] == expected_socket_prefix
	assert cfg.worker.socket_prefix == expected_socket_prefix
	assert cfg.worker.env['VHTTPD_APP'] == expected_php_app
}

fn test_load_vhttpd_config_normalizes_trailing_slashes_in_paths_aliases() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_paths_trailing_slash_config_test')
	config_dir := os.join_path(temp_dir, 'config')
	os.mkdir_all(config_dir) or { panic(err) }
	config_file := os.join_path(config_dir, 'vhttpd.toml')
	expected_root := os.abs_path(temp_dir)
	expected_assets_root := os.join_path(expected_root, 'public')
	expected_vjsx_root := os.join_path(expected_root, 'apps')
	expected_socket_prefix := os.join_path(expected_root, 'run', 'worker')
	os.write_file(config_file, '
[paths]
root = "../"
assets_root = "public/"
vjsx_root = "apps/"
socket_prefix = "run/worker/"

[worker]
socket_prefix = "\${paths.socket_prefix}"

[executor]
kind = "vjsx"

[vjsx]
app_entry = "examples/vjsx/hello-handler.mts"
module_root = "\${paths.vjsx_root}"

[assets]
root = "\${paths.assets_root}"
') or {
		panic(err)
	}
	defer {
		os.rm(config_file) or {}
	}
	cfg := config.load_vhttpd_config(['--config', config_file]) or { panic(err) }
	assert cfg.paths.root == expected_root
	assert cfg.paths.values['assets_root'] == expected_assets_root
	assert cfg.paths.values['vjsx_root'] == expected_vjsx_root
	assert cfg.paths.values['socket_prefix'] == expected_socket_prefix
	assert cfg.worker.socket_prefix == expected_socket_prefix
	assert cfg.vjsx.module_root == expected_vjsx_root
	assert cfg.assets.root == expected_assets_root
}

fn test_resolve_executor_runtime_defaults_to_disabled_executor() {
	selection := executor.ExecutorRuntimeSelection.resolve([]string{},
		config.default_vhttpd_config(), build_executor_factory()) or { panic(err) }
	assert selection.lifecycle.name() == 'disabled'
	assert selection.executor.model() == .worker
	assert selection.executor.kind() == 'none'
	assert selection.executor.provider() == 'none'
	assert selection.worker_backend_mode == .disabled
}

fn test_build_php_worker_command_from_php_section() {
	php_cfg := config.PhpConfig{
		bin:          'php'
		worker_entry: '/tmp/php-worker'
		extensions:   ['/tmp/a.so', '/tmp/b.so']
		args:         ['-d', 'memory_limit=512M']
	}
	cmd := executor.php_worker_runtime_build_command(php_cfg) or { panic(err) }
	assert cmd == "'php' '-d' 'extension=/tmp/a.so' '-d' 'extension=/tmp/b.so' '-d' 'memory_limit=512M' '/tmp/php-worker'"
}

fn test_build_php_cgi_command_from_php_section() {
	php_cfg := config.PhpConfig{
		bin:        'php-cgi'
		extensions: ['/tmp/a.so']
		args:       ['-d', 'memory_limit=256M']
	}
	cmd := executor.php_cgi_runtime_build_command(php_cfg) or { panic(err) }
	assert cmd == "'php-cgi' '-d' 'extension=/tmp/a.so' '-d' 'memory_limit=256M' '-b' '{socket}'"
}

fn test_build_php_worker_command_requires_worker_entry() {
	php_cfg := config.PhpConfig{
		bin: 'php'
	}
	executor.php_worker_runtime_build_command(php_cfg) or {
		assert err.msg() == 'php_worker_entry_missing'
		return
	}
	assert false
}

fn test_build_php_worker_env_prefers_php_app_entry() {
	worker_env := {
		'APP_ENV':    'dev'
		'VHTTPD_APP': '/tmp/from-env.php'
	}
	php_cfg := config.PhpConfig{
		app_entry: '/tmp/from-php.php'
	}
	env := executor.php_worker_runtime_build_env(worker_env, php_cfg)
	assert env['APP_ENV'] == 'dev'
	assert env['VHTTPD_APP'] == '/tmp/from-php.php'
}

fn test_builtin_logic_executor_spec_resolves_php_runtime_config_overrides_from_cli() {
	mut cfg := config.default_vhttpd_config()
	cfg.php.bin = 'php'
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_php_cli_override_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	worker_entry := os.join_path(temp_dir, 'php-worker')
	app_entry := os.join_path(temp_dir, 'app.php')
	ext_a := os.join_path(temp_dir, 'a.so')
	ext_b := os.join_path(temp_dir, 'b.so')
	os.write_file(worker_entry, '#!/bin/sh') or { panic(err) }
	os.write_file(app_entry, '<?php return [];') or { panic(err) }
	os.write_file(ext_a, '') or { panic(err) }
	os.write_file(ext_b, '') or { panic(err) }
	defer {
		os.rm(worker_entry) or {}
		os.rm(app_entry) or {}
		os.rm(ext_a) or {}
		os.rm(ext_b) or {}
	}
	cfg.php.worker_entry = worker_entry
	cfg.php.app_entry = app_entry
	cfg.php.extensions = [ext_a]
	php_spec := executor.builtin_executor_spec_find('php') or { panic(err) }
	php_cfg := php_spec.resolve_php_runtime_config(['--php-bin', 'php82', '--php-worker-entry',
		worker_entry, '--php-app-entry', app_entry, '--php-extension', ext_a, '--php-extension',
		ext_b, '--php-arg', '-d', '--php-arg', 'memory_limit=512M'], cfg) or { panic(err) }
	assert php_cfg.bin == 'php82'
	assert php_cfg.worker_entry == worker_entry
	assert php_cfg.app_entry == app_entry
	assert php_cfg.extensions.len == 2
	assert php_cfg.extensions[0] == ext_a
	assert php_cfg.extensions[1] == ext_b
	assert php_cfg.args.len == 2
	assert php_cfg.args[0] == '-d'
	assert php_cfg.args[1] == 'memory_limit=512M'
}

fn test_arg_string_list_or_supports_repeated_and_csv_values() {
	values := config.CliArgs.string_list_or(['--php-extension', '/tmp/a.so',
		'--php-extension=/tmp/b.so,/tmp/c.so'], '--php-extension', [])
	assert values.len == 3
	assert values[0] == '/tmp/a.so'
	assert values[1] == '/tmp/b.so'
	assert values[2] == '/tmp/c.so'
}

fn test_builtin_logic_executor_spec_resolve_php_runtime_config_reports_missing_paths() {
	mut cfg := config.default_vhttpd_config()
	cfg.php.bin = 'php'
	cfg.php.worker_entry = '/tmp/definitely-missing-worker'
	php_spec := executor.builtin_executor_spec_find('php') or { panic(err) }
	php_spec.resolve_php_runtime_config([]string{}, cfg) or {
		assert err.msg() == 'php_worker_entry_not_found:/tmp/definitely-missing-worker'
		return
	}
	assert false
}

fn test_resolve_executor_runtime_builds_vjsx_executor() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_executor_runtime_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'handler.js')
	os.write_file(app_file, 'globalThis.__vhttpd_handle = (ctx) => ctx.text("ok");') or {
		panic(err)
	}
	defer {
		os.rm(app_file) or {}
	}
	selection := executor.ExecutorRuntimeSelection.resolve(['--executor', 'vjsx', '--vjsx-entry',
		app_file, '--vjsx-thread-count', '2', '--vjsx-runtime-profile', 'script'],
		config.default_vhttpd_config(), build_executor_factory()) or { panic(err) }
	assert selection.lifecycle.name() == 'embedded_host'
	assert selection.executor.model() == .embedded
	assert selection.executor.kind() == 'vjsx'
	assert selection.executor.provider() == 'vjsx'
	assert selection.worker_backend_mode == .disabled
}

fn test_normalize_executor_kind_accepts_aliases() {
	assert (executor.builtin_executor_spec_find('none') or { panic(err) }).kind == 'none'
	assert (executor.builtin_executor_spec_find('disabled') or { panic(err) }).kind == 'none'
	assert (executor.builtin_executor_spec_find('noop') or { panic(err) }).kind == 'none'
	assert (executor.builtin_executor_spec_find('php-worker') or { panic(err) }).kind == 'php'
	assert (executor.builtin_executor_spec_find('php_worker') or { panic(err) }).kind == 'php'
	assert (executor.builtin_executor_spec_find('vjsx') or { panic(err) }).kind == 'vjsx'
}

fn test_builtin_logic_executor_spec_exposes_runtime_models() {
	none_spec := executor.builtin_executor_spec_find('none') or { panic(err) }
	assert none_spec.matches_kind('none')
	assert none_spec.matches_kind('disabled')
	assert none_spec.provider == 'none'
	assert none_spec.logic_model == .worker
	assert none_spec.worker_backend_mode == .disabled
	assert none_spec.lifecycle.name() == 'disabled'
	assert none_spec.config_surface.section == 'none'
	php_spec := executor.builtin_executor_spec_find('php') or { panic(err) }
	assert php_spec.matches_kind('php-worker')
	assert php_spec.provider == 'php-worker'
	assert php_spec.logic_model == .worker
	assert php_spec.worker_backend_mode == .required
	assert php_spec.lifecycle.name() == 'php_worker_host'
	assert php_spec.config_surface.section == 'php'
	assert php_spec.config_surface.app_entry_flag == '--php-app-entry'
	assert php_spec.config_surface.worker_entry_flag == '--php-worker-entry'
	vjsx_spec := executor.builtin_executor_spec_find('vjsx') or { panic(err) }
	assert vjsx_spec.matches_kind('vjsx')
	assert vjsx_spec.provider == 'vjsx'
	assert vjsx_spec.logic_model == .embedded
	assert vjsx_spec.worker_backend_mode == .disabled
	assert vjsx_spec.lifecycle.name() == 'embedded_host'
	assert vjsx_spec.config_surface.section == 'vjsx'
	assert vjsx_spec.config_surface.app_entry_flag == '--vjsx-entry'
	assert vjsx_spec.config_surface.module_root_flag == '--vjsx-module-root'
	assert vjsx_spec.config_surface.build_root_flag == '--vjsx-build-root'
	assert vjsx_spec.config_surface.lane_count_flag == '--vjsx-thread-count'
	vjsx_snapshot := vjsx_spec.admin_snapshot()
	assert vjsx_snapshot.kind == 'vjsx'
	assert vjsx_snapshot.logic_provider == 'vjsx'
	assert vjsx_snapshot.logic_executor_lifecycle == 'embedded_host'
	assert vjsx_snapshot.config_surface.section == 'vjsx'
}

fn test_admin_logic_executor_specs_snapshot_lists_builtin_executors() {
	mut app := App{}
	specs := app.admin_logic_executor_specs_snapshot()
	assert specs.map(it.kind) == ['proxy', 'none', 'php', 'php-cgi', 'vjsx']
	assert specs[0].logic_provider == 'proxy'
	assert specs[0].logic_executor_lifecycle == 'proxy'
	assert specs[0].logic_executor_model == 'embedded'
	assert specs[0].worker_backend_mode == 'disabled'
	assert specs[0].config_surface.section == 'proxy'
	snapshot := specs[1..]
	assert snapshot[0].kind == 'none'
	assert snapshot[0].logic_provider == 'none'
	assert snapshot[0].logic_executor_lifecycle == 'disabled'
	assert snapshot[0].logic_executor_model == 'worker'
	assert snapshot[0].worker_backend_mode == 'disabled'
	assert snapshot[0].config_surface.section == 'none'
	assert 'disabled' in snapshot[0].aliases
	assert snapshot[1].kind == 'php'
	assert snapshot[1].logic_provider == 'php-worker'
	assert snapshot[1].logic_executor_lifecycle == 'php_worker_host'
	assert snapshot[1].logic_executor_model == 'worker'
	assert snapshot[1].worker_backend_mode == 'required'
	assert snapshot[1].config_surface.section == 'php'
	assert snapshot[1].config_surface.worker_entry_flag == '--php-worker-entry'
	assert 'php-worker' in snapshot[1].aliases
	assert snapshot[2].kind == 'php-cgi'
	assert snapshot[2].logic_provider == 'php-cgi'
	assert snapshot[2].logic_executor_lifecycle == 'php_cgi_host'
	assert snapshot[2].logic_executor_model == 'worker'
	assert snapshot[2].worker_backend_mode == 'required'
	assert snapshot[2].config_surface.section == 'php'
	assert snapshot[2].config_surface.worker_entry_flag == '--php-worker-entry'
	assert 'php-cgi' in snapshot[2].aliases
	assert snapshot[3].kind == 'vjsx'
	assert snapshot[3].logic_provider == 'vjsx'
	assert snapshot[3].logic_executor_lifecycle == 'embedded_host'
	assert snapshot[3].logic_executor_model == 'embedded'
	assert snapshot[3].worker_backend_mode == 'disabled'
	assert snapshot[3].config_surface.section == 'vjsx'
	assert snapshot[3].config_surface.app_entry_flag == '--vjsx-entry'
	assert snapshot[3].config_surface.build_root_flag == '--vjsx-build-root'
	assert snapshot[3].config_surface.signature_root_flag == '--vjsx-signature-root'
}

fn test_internal_admin_executors_returns_builtin_executor_specs() {
	mut app := App{}
	resp := app.internal_admin_dispatch(admin.InternalAdminRequest{
		mode:   'vhttpd_admin'
		method: 'GET'
		path:   '/admin/executors'
	})
	assert resp.status == 200
	specs := json.decode[[]executor.AdminLogicExecutorSpecSnapshot](resp.body) or { panic(err) }
	assert specs.map(it.kind) == ['proxy', 'none', 'php', 'php-cgi', 'vjsx']
	assert specs[0].logic_provider == 'proxy'
	assert specs[0].config_surface.section == 'proxy'
	snapshot := specs[1..]
	assert snapshot[0].kind == 'none'
	assert snapshot[0].logic_provider == 'none'
	assert snapshot[0].logic_executor_lifecycle == 'disabled'
	assert snapshot[0].config_surface.section == 'none'
	assert snapshot[1].kind == 'php'
	assert snapshot[1].logic_provider == 'php-worker'
	assert snapshot[1].logic_executor_lifecycle == 'php_worker_host'
	assert snapshot[1].config_surface.section == 'php'
	assert snapshot[2].kind == 'php-cgi'
	assert snapshot[2].logic_provider == 'php-cgi'
	assert snapshot[2].logic_executor_lifecycle == 'php_cgi_host'
	assert snapshot[2].config_surface.section == 'php'
	assert snapshot[3].kind == 'vjsx'
	assert snapshot[3].logic_provider == 'vjsx'
	assert snapshot[3].logic_executor_lifecycle == 'embedded_host'
	assert snapshot[3].config_surface.section == 'vjsx'
}

fn test_php_worker_executor_lifecycle_prepares_worker_command_and_env() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_php_executor_lifecycle_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	worker_entry := os.join_path(temp_dir, 'php-worker.php')
	app_entry := os.join_path(temp_dir, 'app.php')
	os.write_file(worker_entry, '<?php echo "worker";') or { panic(err) }
	os.write_file(app_entry, '<?php echo "app";') or { panic(err) }
	defer {
		os.rm(worker_entry) or {}
		os.rm(app_entry) or {}
	}
	mut cfg := config.default_vhttpd_config()
	cfg.php.worker_entry = worker_entry
	cfg.php.app_entry = app_entry
	mut state := executor.ExecutorBootstrapState{
		worker_autostart: true
		worker_env:       {
			'APP_ENV': 'test'
		}
	}
	executor.php_worker_executor_lifecycle().prepare_bootstrap([]string{}, cfg, mut state) or {
		panic(err)
	}
	assert state.worker_env['APP_ENV'] == 'test'
	assert state.worker_env['VHTTPD_APP'] == app_entry
	assert state.worker_cmd.contains(worker_entry)
}

fn test_runtime_scheme_is_injected_before_worker_start() {
	mut app := App{
		engines: EngineRuntime{
			primary:    &worker.WorkerState{
				worker_backend: worker.WorkerBackendRuntime{
					env: {
						'APP_ENV': 'dev'
					}
				}
			}
			additional: {
				'php-cgi': &worker.WorkerState{
					worker_backend: worker.WorkerBackendRuntime{
						env: {
							'CGI_ENV': 'dev'
						}
					}
				}
			}
		}
	}
	apply_runtime_scheme_to_worker_envs(mut app, 'https')
	assert app.engines.primary.worker_backend.env['APP_ENV'] == 'dev'
	assert app.engines.primary.worker_backend.env['VHTTPD_SCHEME'] == 'https'
	assert app.engines.primary.worker_backend.env['VHTTPD_REQUEST_SCHEME'] == 'https'
	cgi_worker := app.engines.additional['php-cgi'] or { panic('missing php-cgi worker') }
	assert cgi_worker.worker_backend.env['CGI_ENV'] == 'dev'
	assert cgi_worker.worker_backend.env['VHTTPD_SCHEME'] == 'https'
	assert cgi_worker.worker_backend.env['VHTTPD_REQUEST_SCHEME'] == 'https'
}

fn test_embedded_executor_lifecycle_disables_worker_backend_features() {
	mut state := executor.ExecutorBootstrapState{
		worker_sockets:          ['/tmp/a.sock']
		stream_dispatch:         true
		websocket_dispatch_mode: true
		worker_autostart:        true
		worker_cmd:              'php worker.php'
		worker_env:              {
			'VHTTPD_APP': '/tmp/app.php'
		}
	}
	executor.embedded_executor_lifecycle().prepare_bootstrap([]string{},
		config.default_vhttpd_config(), mut state) or { panic(err) }
	assert state.worker_sockets.len == 0
	assert !state.stream_dispatch
	assert state.websocket_dispatch_mode
	assert !state.worker_autostart
	assert state.worker_cmd == ''
	assert state.worker_env['VHTTPD_APP'] == '/tmp/app.php'
}

fn test_resolve_logic_executor_runtime_plan_defaults_to_php_worker_host() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_executor_runtime_plan_php_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	worker_entry := os.join_path(temp_dir, 'php-worker.php')
	app_entry := os.join_path(temp_dir, 'app.php')
	os.write_file(worker_entry, '<?php echo "worker";') or { panic(err) }
	os.write_file(app_entry, '<?php echo "app";') or { panic(err) }
	defer {
		os.rm(worker_entry) or {}
		os.rm(app_entry) or {}
	}
	mut cfg := config.default_vhttpd_config()
	cfg.php.worker_entry = worker_entry
	cfg.php.app_entry = app_entry
	plan := executor.LogicExecutorRuntimePlan.resolve([]string{}, cfg, [
		'/tmp/a.sock',
	], true, true, true, '', {
		'APP_ENV': 'dev'
	}) or { panic(err) }
	assert plan.executor.kind() == 'php'
	assert plan.lifecycle.name() == 'php_worker_host'
	assert plan.worker_backend_mode == .required
	assert plan.bootstrap.worker_sockets == ['/tmp/a.sock']
	assert plan.bootstrap.stream_dispatch
	assert plan.bootstrap.websocket_dispatch_mode
	assert plan.bootstrap.worker_autostart
	assert plan.bootstrap.worker_env['APP_ENV'] == 'dev'
	assert plan.bootstrap.worker_env['VHTTPD_APP'] == app_entry
	assert plan.bootstrap.worker_cmd.contains(worker_entry)
}

fn test_resolve_logic_executor_runtime_plan_defaults_to_disabled_executor() {
	plan := executor.LogicExecutorRuntimePlan.resolve([]string{}, config.default_vhttpd_config(), [
		'/tmp/a.sock',
	], true, true, true, 'php worker.php', {
		'APP_ENV': 'dev'
	}) or { panic(err) }
	assert plan.executor.kind() == 'none'
	assert plan.lifecycle.name() == 'disabled'
	assert plan.worker_backend_mode == .disabled
	assert plan.bootstrap.worker_sockets.len == 0
	assert !plan.bootstrap.stream_dispatch
	assert !plan.bootstrap.websocket_dispatch_mode
	assert !plan.bootstrap.worker_autostart
	assert plan.bootstrap.worker_cmd == ''
	assert plan.bootstrap.worker_env['APP_ENV'] == 'dev'
}

fn test_resolve_logic_executor_runtime_plan_for_vjsx_disables_worker_bootstrap() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_executor_runtime_plan_vjsx_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'app.mts')
	os.write_file(app_file,
		'export default { async handle() { return { status: 200, body: "ok" }; } };') or {
		panic(err)
	}
	defer {
		os.rm(app_file) or {}
	}
	plan := executor.LogicExecutorRuntimePlan.resolve(['--executor', 'vjsx', '--vjsx-entry', app_file],
		config.default_vhttpd_config(), ['/tmp/a.sock'], true, true, true, 'php worker.php', {
			'VHTTPD_APP': '/tmp/app.php'
		}) or { panic(err) }
	assert plan.executor.kind() == 'vjsx'
	assert plan.lifecycle.name() == 'embedded_host'
	assert plan.worker_backend_mode == .disabled
	assert plan.bootstrap.worker_sockets.len == 0
	assert !plan.bootstrap.stream_dispatch
	assert plan.bootstrap.websocket_dispatch_mode
	assert !plan.bootstrap.worker_autostart
	assert plan.bootstrap.worker_cmd == ''
	assert plan.bootstrap.worker_env['VHTTPD_APP'] == '/tmp/app.php'
}

fn test_builtin_logic_executor_spec_runtime_selection_builds_vjsx_executor() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_executor_spec_selection_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'app.mts')
	os.write_file(app_file,
		'export default { async handle() { return { status: 200, body: "ok" }; } };') or {
		panic(err)
	}
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	spec := executor.builtin_executor_spec_find('vjsx') or { panic(err) }
	selection := spec.runtime_selection(['--vjsx-entry', app_file], config.default_vhttpd_config(),
		build_executor_factory()) or { panic(err) }
	assert selection.executor.kind() == 'vjsx'
	assert selection.executor.model() == .embedded
	assert selection.worker_backend_mode == .disabled
	assert selection.lifecycle.name() == 'embedded_host'
}

fn test_builtin_logic_executor_spec_resolves_vjsx_runtime_config_from_config_surface() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_executor_spec_vjsx_config_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'handler.mts')
	os.write_file(app_file, 'export default {};') or { panic(err) }
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	vjsx_spec := executor.builtin_executor_spec_find('vjsx') or { panic(err) }
	vjsx_cfg := vjsx_spec.resolve_vjsx_runtime_config(['--vjsx-entry', app_file, '--vjsx-build-root',
		os.join_path(temp_dir, 'lane-cache'), '--vjsx-thread-count', '2', '--vjsx-runtime-profile',
		'node'], config.default_vhttpd_config()) or { panic(err) }
	assert vjsx_cfg.app_entry == app_file
	assert vjsx_cfg.thread_count == 2
	assert vjsx_cfg.runtime_profile == 'node'
	assert vjsx_cfg.module_root == temp_dir
	assert vjsx_cfg.build_root == os.join_path(temp_dir, 'lane-cache')
	assert vjsx_cfg.signature_root == temp_dir
}

fn test_build_app_runtime_projects_executor_plan_into_app_state() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_app_runtime_upload_events_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	vjsx_app := os.join_path(temp_dir, 'upload-events.mts')
	os.write_file(vjsx_app,
		'export default { async handle() { return { status: 202, body: "ok" }; } };') or {
		panic(err)
	}
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	mut cfg := config.default_vhttpd_config()
	cfg.mcp.max_sessions = 55
	cfg.mcp.max_pending_messages = 21
	cfg.mcp.session_ttl_seconds = 77
	cfg.openai.enabled = true
	cfg.openai.base_path = '/openai/v1'
	cfg.openai.default_backend = 'main'
	cfg.openai.backends['main'] = config.OpenAIBackendConfig{
		kind:       'http'
		base_url:   'https://api.example.test/v1'
		timeout_ms: 12345
	}
	cfg.openai.routes['demo'] = config.OpenAIRouteConfig{
		models:  ['demo-model']
		backend: 'main'
	}
	cfg.openai.plugin = 'planner'
	cfg.plugins['planner'] = config.PluginConfig{
		entry:           vjsx_app
		runtime_profile: 'node'
		thread_count:    1
	}
	cfg.db.enabled = true
	cfg.db.socket = '/tmp/plan-db.sock'
	cfg.db.driver = 'mysql'
	cfg.db.pool_name = 'plan_pool'
	cfg.db.mysql.database = 'plan_db'
	cfg.cache.enabled = true
	cfg.cache.socket = '/tmp/plan-cache.sock'
	cfg.routes = [
		config.RouteRuleConfig{
			match:    config.RouteMatchConfig{
				path: ['/admin/*']
			}
			executor: 'php-cgi'
		},
		config.RouteRuleConfig{
			match:                        config.RouteMatchConfig{
				method: ['GET']
				path:   ['*.js']
			}
			executor:                     'static'
			cache_control:                'public, max-age=31536000, immutable'
			response_cache_ttl_ms:        60000
			cache_bypass_cookie_patterns: ['session_*']
			cache_ignore_cookie_patterns: ['test_cookie']
			response_headers:             {
				'X-Content-Type-Options': 'nosniff'
			}
			max_body_bytes:               1048576
			required_headers:             {
				'X-API-Key': '*'
			}
			denied_query_patterns:        {
				'debug': '*'
			}
			upload_dir:                   '/tmp/uploads'
			on_completed:                 'vjsx:test.upload.completed'
		},
	]
	cfg.executors = {
		'php-cgi': config.ExecutorSpecConfig{
			executor: config.ExecutorConfig{
				kind: 'php-cgi'
			}
			php:      config.PhpConfig{
				bin: 'php-cgi'
			}
			worker:   config.WorkerConfig{
				autostart:        true
				socket:           '/tmp/cgi.sock'
				queue_capacity:   7
				queue_timeout_ms: 89
			}
		}
		'vjsx':    config.ExecutorSpecConfig{
			executor: config.ExecutorConfig{
				kind: 'vjsx'
			}
			vjsx:     config.VjsxConfig{
				app_entry:   vjsx_app
				module_root: temp_dir
			}
		}
	}
	provider_settings := provider.ProviderRuntimeSettings{
		feishu:         provider.FeishuRuntimeSettings{
			enabled:                    true
			open_base_url:              'https://open.feishu.test'
			reconnect_delay_ms:         1234
			token_refresh_skew_seconds: 45
			recent_event_limit:         67
			apps:                       {
				'main': config.FeishuAppConfig{
					app_id: 'app-1'
				}
			}
		}
		codex:          provider.CodexRuntimeSettings{
			enabled:            true
			url:                'ws://127.0.0.1:4500'
			model:              'gpt-5.4'
			effort:             'medium'
			cwd:                '/tmp/demo'
			approval_policy:    'never'
			sandbox:            'workspace-write'
			reconnect_delay_ms: 2222
			flush_interval_ms:  3333
		}
		ollama_enabled: true
	}
	plan := executor.LogicExecutorRuntimePlan{
		executor:            executor.SocketWorkerExecutor{}
		worker_backend_mode: .required
		lifecycle:           executor.php_worker_executor_lifecycle()
		bootstrap:           executor.ExecutorBootstrapState{
			worker_sockets:          ['/tmp/a.sock']
			stream_dispatch:         true
			websocket_dispatch_mode: false
			worker_autostart:        true
			worker_cmd:              'php worker.php'
			worker_env:              {
				'APP_ENV': 'dev'
			}
		}
	}
	compiled_plan := config.compile_v1_runtime_plan(cfg) or { panic(err) }
	app := build_app_runtime(provider_settings, plan, cfg, compiled_plan, server_lifecycle.AppRuntimeBuildConfig{
		event_log:                     '/tmp/events.ndjson'
		internal_admin_socket:         '/tmp/internal.sock'
		admin_enabled:                 true
		admin_token:                   'secret'
		assets_enabled:                true
		assets_prefix:                 '/assets'
		assets_root:                   '/tmp/assets'
		assets_root_real:              '/private/tmp/assets'
		assets_cache_control:          'public, max-age=60'
		worker_read_timeout_ms:        900
		worker_restart_backoff_ms:     100
		worker_restart_backoff_max_ms: 500
		worker_max_requests:           777
		worker_queue_capacity:         12
		worker_queue_timeout_ms:       34
		workdir:                       '/tmp/workdir'
	})
	assert app.plan.source.compatibility
	assert app.legacy_config.mcp.max_sessions == 55
	assert app.app_build_cfg.worker_queue_capacity == 12
	assert app.protocols.runtime_config_json.contains('"db"')
	assert app.protocols.runtime_plan_json.contains('"version":2')
	assert app.protocols.runtime_plan_json.contains('"pipelines"')
	assert app.engines.primary.worker_backend.sockets == ['/tmp/a.sock']
	assert app.engines.primary.worker_backend.cmd == 'php worker.php'
	assert app.engines.primary.worker_backend.env['APP_ENV'] == 'dev'
	assert app.engines.primary.worker_backend.read_timeout_ms == 900
	assert app.engines.primary.worker_backend.max_requests == 777
	assert app.engines.primary.worker_backend_mode == .required
	assert app.engines.primary.logic_executor.kind() == 'php'
	assert app.engines.primary.lifecycle == 'php_worker_host'
	assert app.control_plane.admin.internal_socket == '/tmp/internal.sock'
	assert app.control_plane.admin.token == 'secret'
	assert app.assets.enabled
	assert app.assets.root_real == '/private/tmp/assets'
	assert app.transport.db.enabled
	assert app.transport.db.socket == '/tmp/plan-db.sock'
	assert app.transport.db.database == 'plan_db'
	assert app.transport.cache.enabled
	assert app.transport.cache.socket == '/tmp/plan-cache.sock'
	assert app.pipelines.http.rules.len == 2
	assert app.pipelines.http.listener_id == 'default'
	assert app.pipelines.http.rules[1].pipeline_id != ''
	assert app.pipelines.http.rules[1].ingress_id == 'listener:default'
	assert app.pipelines.http.rules[1].policy_refs.len > 0
	assert app.pipelines.http.rules[1].policy_refs.any(it.starts_with('policy:'))
	assert app.pipelines.http.rules[1].match_method == ['GET']
	assert app.pipelines.http.rules[1].cache_control == 'public, max-age=31536000, immutable'
	assert app.pipelines.http.rules[1].response_cache_ttl_ms == 60000
	assert app.pipelines.http.rules[1].cache_bypass_cookie_patterns == ['session_*']
	assert app.pipelines.http.rules[1].cache_ignore_cookie_patterns == ['test_cookie']
	assert app.pipelines.http.rules[1].response_headers['X-Content-Type-Options'] == 'nosniff'
	assert app.pipelines.http.rules[1].max_body_bytes == 1048576
	assert app.pipelines.http.rules[1].required_headers['X-API-Key'] == '*'
	assert app.pipelines.http.rules[1].denied_query_patterns['debug'] == '*'
	assert app.pipelines.http.rules[1].upload_dir == '/tmp/uploads'
	assert app.pipelines.http.rules[1].on_completed == 'vjsx:test.upload.completed'
	cgi_worker := app.engines.additional['php-cgi'] or { panic('missing php-cgi worker') }
	assert cgi_worker.worker_backend.queue_capacity == 7
	assert cgi_worker.worker_backend.queue_timeout_ms == 89
	vjsx_worker := app.engines.additional['vjsx'] or { panic('missing vjsx worker') }
	assert vjsx_worker.logic_executor.kind() == 'vjsx'
	assert vjsx_worker.worker_backend_mode == .disabled
	assert app.protocols.mcp.max_sessions == 55
	assert app.protocols.mcp.max_pending_messages == 21
	assert app.protocols.mcp.session_ttl_seconds == 77
	assert app.protocols.openai.enabled
	assert app.protocols.openai.base_path == '/openai/v1'
	assert app.protocols.openai.backends['main'].base_url == 'https://api.example.test/v1'
	assert app.protocols.openai.routes['demo'].models == ['demo-model']
	assert app.protocols.plugins.configs['planner'].app_entry == vjsx_app
	assert app.providers.feishu.enabled
	assert app.providers.feishu.open_base_url == 'https://open.feishu.test'
	assert app.providers.feishu.apps['main'].app_id == 'app-1'
	assert app.providers.codex.runtime.enabled
	assert app.providers.codex.runtime.model == 'gpt-5.4'
	assert app.providers.codex.runtime.flush_interval_ms == 3333
	assert app.providers.codex.ollama_enabled
}

fn test_provider_runtime_settings_are_projected_from_runtime_plan() {
	mut cfg := config.default_vhttpd_config()
	cfg.site.name = 'gateway'
	cfg.feishu.enabled = true
	cfg.feishu.open_base_url = 'https://open.feishu.test'
	cfg.feishu.reconnect_delay_ms = 123
	cfg.feishu.token_refresh_skew_seconds = 45
	cfg.feishu.recent_event_limit = 67
	cfg.feishu.apps['main'] = config.FeishuAppConfig{
		app_id:             'plan-app'
		app_secret:         'plan-secret'
		verification_token: 'verify'
		encrypt_key:        'encrypt'
	}
	cfg.codex.enabled = true
	cfg.codex.model = 'gpt-plan'
	cfg.codex.flush_interval_ms = 789
	cfg.feishu.bridge = config.BridgeConfig{
		enabled:   true
		ws_url:    'wss://relay.test'
		client_id: 'local'
		token:     'token'
		target_id: 'remote'
	}
	plan := config.compile_v1_runtime_plan(cfg) or { panic(err) }
	settings :=
		provider_runtime_settings_from_plan(plan, 'default', provider.ProviderRuntimeSettings{})

	assert settings.feishu.enabled
	assert settings.feishu.open_base_url == 'https://open.feishu.test'
	assert settings.feishu.reconnect_delay_ms == 123
	assert settings.feishu.apps['main'].app_id == 'plan-app'
	assert settings.feishu.apps['main'].verification_token == 'verify'
	assert settings.codex.enabled
	assert settings.codex.model == 'gpt-plan'
	assert settings.codex.flush_interval_ms == 789
	assert settings.bridge.enabled
	assert settings.bridge.ws_url == 'wss://relay.test'
	assert settings.bridge.target_id == 'remote'
}

fn test_provider_runtime_settings_accept_feishu_provider_ingress_adapter() {
	plan := runtime_plan.RuntimePlan{
		adapters:  {
			'feishu-events': runtime_plan.AdapterPlan{
				id:      'feishu-events'
				kind:    'feishu-events'
				options: runtime_plan.PlanOptions{
					strings:      {
						'open_base_url': 'https://open.feishu.provider/open-apis'
					}
					ints:         {
						'reconnect_delay_ms': 456
					}
					bools:        {
						'enabled': true
					}
					record_lists: {
						'apps': [
							{
								'id':                 'main'
								'app_id':             'provider-app'
								'app_secret':         'provider-secret'
								'verification_token': 'provider-token'
								'encrypt_key':        ''
							},
						]
					}
				}
			}
		}
		pipelines: [
			runtime_plan.PipelinePlan{
				id:      'provider/feishu-events'
				ingress: runtime_plan.ResourceRef{
					domain: .provider
					id:     'feishu'
				}
				egress:  runtime_plan.ResourceRef{
					domain: .adapter
					id:     'feishu-events'
				}
			},
		]
	}
	settings :=
		provider_runtime_settings_from_plan(plan, 'web', provider.ProviderRuntimeSettings{})

	assert settings.feishu.enabled
	assert settings.feishu.open_base_url == 'https://open.feishu.provider/open-apis'
	assert settings.feishu.reconnect_delay_ms == 456
	assert settings.feishu.apps['main'].app_id == 'provider-app'
	assert settings.feishu.apps['main'].verification_token == 'provider-token'
}

fn test_provider_runtime_settings_include_v2_provider_driver_plugin() {
	plan := runtime_plan.RuntimePlan{
		providers: {
			'feishu': runtime_plan.ProviderPlan{
				id:           'feishu'
				driver:       'vjsx'
				protocol:     'websocket'
				plugin:       'feishu-provider-runtime'
				capabilities: {
					'send_message': 'feishu.message.send'
				}
				options:      runtime_plan.PlanOptions{
					string_maps: {
						'hooks': {
							'handshake': 'handshake'
							'normalize': 'normalize'
						}
					}
				}
			}
		}
	}
	settings := provider_runtime_settings_from_plan(plan, 'web', provider.ProviderRuntimeSettings{})

	assert settings.runtime_drivers['feishu'] == 'vjsx'
	assert settings.runtime_protocols['feishu'] == 'websocket'
	assert settings.runtime_plugins['feishu'] == 'feishu-provider-runtime'
	assert settings.runtime_capabilities['feishu']['send_message'] == 'feishu.message.send'
	assert settings.runtime_hooks['feishu']['handshake'] == 'handshake'
	assert settings.runtime_hooks['feishu']['normalize'] == 'normalize'
	assert settings.feishu.runtime_driver == 'vjsx'
	assert settings.feishu.runtime_plugin == 'feishu-provider-runtime'
}

fn test_build_app_runtime_applies_v2_provider_runtime_driver_plugin() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_provider_runtime_build_app_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	plugin_file := os.join_path(temp_dir, 'provider-runtime.mts')
	os.write_file(plugin_file, 'export function plugin(req) { return { ok: true }; }') or {
		panic(err)
	}
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	plan := runtime_plan.RuntimePlan{
		listeners: {
			'web': runtime_plan.ListenerPlan{
				id:       'web'
				protocol: 'http'
			}
		}
		engines:   {
			'provider-runtime': runtime_plan.EnginePlan{
				id:      'provider-runtime'
				kind:    'vjsx'
				options: runtime_plan.PlanOptions{
					strings: {
						'entry': plugin_file
					}
				}
			}
		}
		adapters:  {
			'provider-send': runtime_plan.AdapterPlan{
				id:      'provider-send'
				kind:    'provider-action'
				options: runtime_plan.PlanOptions{
					strings: {
						'provider': 'feishu'
						'action':   'send_message'
					}
				}
			}
		}
		providers: {
			'feishu': runtime_plan.ProviderPlan{
				id:     'feishu'
				driver: 'vjsx'
				plugin: 'feishu-provider-runtime'
				engine: runtime_plan.ResourceRef{
					domain: .engine
					id:     'provider-runtime'
				}
			}
		}
		pipelines: [
			runtime_plan.PipelinePlan{
				id:      'provider/action'
				ingress: runtime_plan.ResourceRef{
					domain: .listener
					id:     'web'
				}
				egress:  runtime_plan.ResourceRef{
					domain: .adapter
					id:     'provider-send'
				}
			},
		]
	}
	executor_plan := executor.LogicExecutorRuntimePlan{
		executor:  executor.DisabledLogicExecutor{}
		lifecycle: executor.disabled_executor_lifecycle()
	}
	mut app := build_app_runtime(provider.ProviderRuntimeSettings{}, executor_plan,
		config.default_vhttpd_config(), plan, server_lifecycle.AppRuntimeBuildConfig{
			plan_listener_id: 'web'
		})
	defer {
		app.close_all_plugins()
	}

	assert app.providers.provider_runtime_driver('feishu') == 'vjsx'
	assert app.providers.provider_runtime_plugin('feishu') == 'feishu-provider-runtime'
	assert 'feishu-provider-runtime' in app.protocols.plugins.configs
	assert 'feishu-provider-runtime' in app.protocols.plugins.vjsx
}

fn test_build_app_runtime_applies_v2_provider_runtime_from_toml() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_provider_runtime_toml_build_app_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	plugin_file := os.join_path(temp_dir, 'provider-runtime.mts')
	config_file := os.join_path(temp_dir, 'vhttpd.toml')
	os.write_file(plugin_file, 'export function plugin(req) { return { ok: true }; }') or {
		panic(err)
	}
	os.write_file(config_file, '
version = 2

[listeners.web]
protocol = "http"
transport = "tcp"
host = "127.0.0.1"
port = 18080

[engines.provider-runtime]
kind = "vjsx"
entry = "${plugin_file}"
runtime_profile = "node"
thread_count = 1

[providers.feishu.runtime]
driver = "vjsx"
protocol = "websocket"
plugin = "feishu-provider-runtime"
engine = "engine:provider-runtime"

[providers.feishu.capabilities]
send_message = "feishu.message.send"

[providers.feishu.hooks]
handshake = "handshake"
normalize = "normalize"

[adapters.provider-send]
kind = "provider-action"
provider = "feishu"
action = "send_message"

[[pipelines]]
id = "provider/action"
ingress = "listener:web"
match.methods = ["POST"]
match.paths = ["/provider-action"]
egress = "adapter:provider-send"
') or {
		panic(err)
	}
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	plan := config.load_runtime_plan_file(config_file) or { panic(err) }
	executor_plan := executor.LogicExecutorRuntimePlan{
		executor:  executor.DisabledLogicExecutor{}
		lifecycle: executor.disabled_executor_lifecycle()
	}
	mut app := build_app_runtime(provider.ProviderRuntimeSettings{}, executor_plan,
		config.default_vhttpd_config(), plan, server_lifecycle.AppRuntimeBuildConfig{
			plan_listener_id: 'web'
		})
	defer {
		app.close_all_plugins()
	}

	assert app.providers.provider_runtime_driver('feishu') == 'vjsx'
	assert app.providers.provider_runtime_protocol('feishu') == 'websocket'
	assert app.providers.provider_runtime_plugin('feishu') == 'feishu-provider-runtime'
	assert app.providers.provider_runtime_capability('feishu', 'send_message') == 'feishu.message.send'
	assert app.providers.provider_runtime_hook('feishu', 'handshake') == 'handshake'
	assert app.providers.provider_runtime_hook('feishu', 'normalize') == 'normalize'
	assert 'feishu-provider-runtime' in app.protocols.plugins.configs
	assert 'feishu-provider-runtime' in app.protocols.plugins.vjsx
}

fn test_provider_startup_keeps_v2_provider_runtime_driver() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_provider_runtime_startup_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	plugin_file := os.join_path(temp_dir, 'provider-runtime.mts')
	os.write_file(plugin_file, '
export function plugin(req) {
  return {
    ok: true,
    source: "vjsx-provider-action",
    capability: req.capability,
    provider: req.metadata.provider,
    action: req.metadata.action,
  };
}
') or {
		panic(err)
	}
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	plan := runtime_plan.RuntimePlan{
		listeners: {
			'web': runtime_plan.ListenerPlan{
				id:       'web'
				protocol: 'http'
			}
		}
		engines:   {
			'provider-runtime': runtime_plan.EnginePlan{
				id:      'provider-runtime'
				kind:    'vjsx'
				options: runtime_plan.PlanOptions{
					strings: {
						'entry': plugin_file
					}
				}
			}
		}
		adapters:  {
			'provider-send': runtime_plan.AdapterPlan{
				id:      'provider-send'
				kind:    'provider-action'
				options: runtime_plan.PlanOptions{
					strings: {
						'provider': 'feishu'
						'action':   'send_message'
					}
				}
			}
		}
		providers: {
			'feishu': runtime_plan.ProviderPlan{
				id:           'feishu'
				driver:       'vjsx'
				plugin:       'feishu-provider-runtime'
				engine:       runtime_plan.ResourceRef{
					domain: .engine
					id:     'provider-runtime'
				}
				capabilities: {
					'send_message': 'feishu.message.send'
				}
			}
		}
		pipelines: [
			runtime_plan.PipelinePlan{
				id:      'provider/action'
				ingress: runtime_plan.ResourceRef{
					domain: .listener
					id:     'web'
				}
				egress:  runtime_plan.ResourceRef{
					domain: .adapter
					id:     'provider-send'
				}
			},
		]
	}
	executor_plan := executor.LogicExecutorRuntimePlan{
		executor:  executor.DisabledLogicExecutor{}
		lifecycle: executor.disabled_executor_lifecycle()
	}
	mut app := build_app_runtime(provider.ProviderRuntimeSettings{}, executor_plan,
		config.default_vhttpd_config(), plan, server_lifecycle.AppRuntimeBuildConfig{
			plan_listener_id: 'web'
		})
	defer {
		app.close_all_plugins()
	}
	ProviderStartupRuntime.initialize(mut app)
	resp := app.dispatch_provider_runtime_action(ProviderRuntimeActionRequest{
		provider: 'feishu'
		action:   'send_message'
		payload:  '{"receive_id":"chat"}'
	})

	assert app.providers.provider_runtime_driver('feishu') == 'vjsx'
	assert resp.ok
	assert resp.result.contains('"source":"vjsx-provider-action"')
	assert resp.result.contains('"capability":"feishu.message.send"')
}

fn test_provider_runtime_settings_are_scoped_to_listener_pipeline() {
	fallback := provider.ProviderRuntimeSettings{
		codex: provider.CodexRuntimeSettings{
			enabled: false
			model:   'fallback-model'
		}
	}
	plan := runtime_plan.RuntimePlan{
		listeners: {
			'web':   runtime_plan.ListenerPlan{
				id:       'web'
				protocol: 'http'
			}
			'admin': runtime_plan.ListenerPlan{
				id:       'admin'
				protocol: 'http'
			}
		}
		adapters:  {
			'app':   runtime_plan.AdapterPlan{
				id:      'app'
				kind:    'fixed-response'
				options: runtime_plan.PlanOptions{
					strings: {
						'status': '200'
						'body':   'ok'
					}
				}
			}
			'codex': runtime_plan.AdapterPlan{
				id:      'codex'
				kind:    'codex'
				options: runtime_plan.PlanOptions{
					bools:   {
						'enabled': true
					}
					strings: {
						'model': 'admin-model'
					}
				}
			}
		}
		pipelines: [
			runtime_plan.PipelinePlan{
				id:      'web/app'
				ingress: runtime_plan.ResourceRef{
					domain: .listener
					id:     'web'
				}
				egress:  runtime_plan.ResourceRef{
					domain: .adapter
					id:     'app'
				}
			},
			runtime_plan.PipelinePlan{
				id:      'admin/codex'
				ingress: runtime_plan.ResourceRef{
					domain: .listener
					id:     'admin'
				}
				egress:  runtime_plan.ResourceRef{
					domain: .adapter
					id:     'codex'
				}
			},
		]
	}

	web_settings := provider_runtime_settings_from_plan(plan, 'web', fallback)
	admin_settings := provider_runtime_settings_from_plan(plan, 'admin', fallback)

	assert !web_settings.codex.enabled
	assert web_settings.codex.model == 'fallback-model'
	assert admin_settings.codex.enabled
	assert admin_settings.codex.model == 'admin-model'
}

fn test_provider_bridge_settings_are_scoped_to_listener_relay_target() {
	plan := runtime_plan.RuntimePlan{
		listeners: {
			'web_a':   runtime_plan.ListenerPlan{
				id:       'web_a'
				protocol: 'http'
			}
			'web_b':   runtime_plan.ListenerPlan{
				id:       'web_b'
				protocol: 'http'
			}
			'relay_a': runtime_plan.ListenerPlan{
				id:       'relay_a'
				protocol: 'websocket'
			}
			'relay_b': runtime_plan.ListenerPlan{
				id:       'relay_b'
				protocol: 'websocket'
			}
		}
		relays:    {
			'edge_a': runtime_plan.RelayPlan{
				id:      'edge_a'
				carrier: 'websocket'
				ingress: runtime_plan.ResourceRef{
					domain: .listener
					id:     'relay_a'
				}
				options: runtime_plan.PlanOptions{
					strings: {
						'enabled': 'true'
						'url':     'wss://edge-a.test'
						'node_id': 'local-a'
					}
				}
			}
			'edge_b': runtime_plan.RelayPlan{
				id:      'edge_b'
				carrier: 'websocket'
				ingress: runtime_plan.ResourceRef{
					domain: .listener
					id:     'relay_b'
				}
				options: runtime_plan.PlanOptions{
					strings: {
						'enabled': 'true'
						'url':     'wss://edge-b.test'
						'node_id': 'local-b'
					}
				}
			}
		}
		adapters:  {
			'relay_a': runtime_plan.AdapterPlan{
				id:      'relay_a'
				kind:    'relay-delivery'
				options: runtime_plan.PlanOptions{
					strings: {
						'target': 'relay:edge_a'
					}
				}
			}
			'relay_b': runtime_plan.AdapterPlan{
				id:      'relay_b'
				kind:    'relay-delivery'
				options: runtime_plan.PlanOptions{
					strings: {
						'target': 'relay:edge_b'
					}
				}
			}
		}
		pipelines: [
			runtime_plan.PipelinePlan{
				id:      'web_a/relay'
				ingress: runtime_plan.ResourceRef{
					domain: .listener
					id:     'web_a'
				}
				egress:  runtime_plan.ResourceRef{
					domain: .adapter
					id:     'relay_a'
				}
			},
			runtime_plan.PipelinePlan{
				id:      'web_b/relay'
				ingress: runtime_plan.ResourceRef{
					domain: .listener
					id:     'web_b'
				}
				egress:  runtime_plan.ResourceRef{
					domain: .adapter
					id:     'relay_b'
				}
			},
		]
	}

	web_a_settings :=
		provider_runtime_settings_from_plan(plan, 'web_a', provider.ProviderRuntimeSettings{})
	web_b_settings :=
		provider_runtime_settings_from_plan(plan, 'web_b', provider.ProviderRuntimeSettings{})
	relay_a_settings :=
		provider_runtime_settings_from_plan(plan, 'relay_a', provider.ProviderRuntimeSettings{})

	assert web_a_settings.bridge.ws_url == 'wss://edge-a.test'
	assert web_a_settings.bridge.client_id == 'local-a'
	assert web_b_settings.bridge.ws_url == 'wss://edge-b.test'
	assert web_b_settings.bridge.client_id == 'local-b'
	assert relay_a_settings.bridge.ws_url == 'wss://edge-a.test'
}

fn test_prepare_server_runtime_files_creates_parent_dirs_without_publishing_pid() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_runtime_files_test')
	event_log := os.join_path(temp_dir, 'logs', 'events.ndjson')
	pid_file := os.join_path(temp_dir, 'run', 'vhttpd.pid')
	internal_socket := server_lifecycle.prepare_server_runtime_files_for_label(event_log, pid_file, '') or {
		panic(err)
	}
	defer {
		os.rm(pid_file) or {}
		os.rmdir_all(temp_dir) or {}
	}
	assert os.exists(os.dir(event_log))
	assert os.exists(os.dir(pid_file))
	assert !os.exists(pid_file)
	assert internal_socket.starts_with('/tmp/vhttpd_admin_')
}

fn test_resolve_server_runtime_config_builds_php_runtime_state() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_server_runtime_php_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	worker_entry := os.join_path(temp_dir, 'php-worker.php')
	app_entry := os.join_path(temp_dir, 'app.php')
	event_log := os.join_path(temp_dir, 'logs', 'events.ndjson')
	pid_file := os.join_path(temp_dir, 'run', 'vhttpd.pid')
	os.write_file(worker_entry, '<?php echo "worker";') or { panic(err) }
	os.write_file(app_entry, '<?php echo "app";') or { panic(err) }
	defer {
		os.rm(worker_entry) or {}
		os.rm(app_entry) or {}
		os.rm(pid_file) or {}
		os.rmdir_all(temp_dir) or {}
	}
	mut cfg := config.default_vhttpd_config()
	cfg.server.host = '0.0.0.0'
	cfg.server.port = 19881
	cfg.files.event_log = event_log
	cfg.files.pid_file = pid_file
	cfg.php.worker_entry = worker_entry
	cfg.php.app_entry = app_entry
	cfg.worker.autostart = true
	cfg.worker.stream_dispatch = true
	cfg.worker.websocket_dispatch = true
	cfg.worker.queue_capacity = 9
	cfg.worker.queue_timeout_ms = 88
	runtime_cfg := server_lifecycle.ServerRuntimeConfig.resolve([]string{}, cfg) or { panic(err) }
	assert runtime_cfg.host == '0.0.0.0'
	assert runtime_cfg.port == 19881
	assert runtime_cfg.admin_host == '127.0.0.1'
	assert !runtime_cfg.admin_enabled
	assert runtime_cfg.executor_plan.executor.kind() == 'php'
	assert runtime_cfg.executor_plan.lifecycle.name() == 'php_worker_host'
	assert runtime_cfg.executor_plan.bootstrap.worker_autostart
	assert runtime_cfg.executor_plan.bootstrap.stream_dispatch
	assert runtime_cfg.executor_plan.bootstrap.websocket_dispatch_mode
	assert runtime_cfg.executor_plan.bootstrap.worker_env['VHTTPD_APP'] == app_entry
	assert runtime_cfg.executor_plan.bootstrap.worker_cmd.contains(worker_entry)
	assert runtime_cfg.app_build_cfg.event_log == event_log
	assert runtime_cfg.app_build_cfg.worker_queue_capacity == 9
	assert runtime_cfg.internal_admin_socket.starts_with('/tmp/vhttpd_admin_')
	assert !os.exists(pid_file)
}

fn test_resolve_server_runtime_config_defaults_to_disabled_executor_without_app_logic() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_server_runtime_disabled_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	event_log := os.join_path(temp_dir, 'logs', 'events.ndjson')
	pid_file := os.join_path(temp_dir, 'run', 'vhttpd.pid')
	defer {
		os.rm(pid_file) or {}
		os.rmdir_all(temp_dir) or {}
	}
	mut cfg := config.default_vhttpd_config()
	cfg.server.host = '127.0.0.1'
	cfg.server.port = 18081
	cfg.files.event_log = event_log
	cfg.files.pid_file = pid_file
	runtime_cfg := server_lifecycle.ServerRuntimeConfig.resolve([]string{}, cfg) or { panic(err) }
	assert runtime_cfg.executor_plan.executor.kind() == 'none'
	assert runtime_cfg.executor_plan.lifecycle.name() == 'disabled'
	assert runtime_cfg.executor_plan.worker_backend_mode == .disabled
	assert runtime_cfg.executor_plan.bootstrap.worker_sockets.len == 0
	assert !runtime_cfg.executor_plan.bootstrap.worker_autostart
	assert runtime_cfg.executor_plan.bootstrap.worker_cmd == ''
	assert !os.exists(pid_file)
}

fn test_resolve_server_runtime_config_builds_vjsx_embedded_runtime_state() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_server_runtime_vjsx_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'app.mts')
	assets_root := os.join_path(temp_dir, 'public')
	event_log := os.join_path(temp_dir, 'logs', 'events.ndjson')
	pid_file := os.join_path(temp_dir, 'run', 'vhttpd.pid')
	os.mkdir_all(assets_root) or { panic(err) }
	os.write_file(app_file,
		'export default { async handle() { return { status: 200, body: "ok" }; } };') or {
		panic(err)
	}
	defer {
		os.rm(app_file) or {}
		os.rm(pid_file) or {}
		os.rmdir_all(temp_dir) or {}
	}
	mut cfg := config.default_vhttpd_config()
	cfg.server.host = '127.0.0.9'
	cfg.server.port = 18888
	cfg.files.event_log = event_log
	cfg.files.pid_file = pid_file
	cfg.executor.kind = 'vjsx'
	cfg.vjsx.app_entry = app_file
	cfg.vjsx.module_root = temp_dir
	cfg.assets.enabled = true
	cfg.assets.prefix = '/static'
	cfg.assets.root = assets_root
	cfg.assets.cache_control = 'public, max-age=300'
	cfg.admin.host = ''
	cfg.admin.port = 19983
	cfg.admin.token = 'admin-secret'
	runtime_cfg := server_lifecycle.ServerRuntimeConfig.resolve([]string{}, cfg) or { panic(err) }
	assert runtime_cfg.host == '127.0.0.9'
	assert runtime_cfg.port == 18888
	assert runtime_cfg.admin_enabled
	assert runtime_cfg.admin_host == '127.0.0.1'
	assert runtime_cfg.admin_port == 19983
	assert runtime_cfg.admin_token == 'admin-secret'
	assert runtime_cfg.executor_plan.executor.kind() == 'vjsx'
	assert runtime_cfg.executor_plan.lifecycle.name() == 'embedded_host'
	assert runtime_cfg.executor_plan.bootstrap.worker_sockets.len == 0
	assert !runtime_cfg.executor_plan.bootstrap.worker_autostart
	assert !runtime_cfg.executor_plan.bootstrap.stream_dispatch
	assert !runtime_cfg.executor_plan.bootstrap.websocket_dispatch_mode
	assert runtime_cfg.app_build_cfg.assets_enabled
	assert runtime_cfg.app_build_cfg.assets_prefix == '/static'
	assert runtime_cfg.app_build_cfg.assets_root == assets_root
	assert runtime_cfg.app_build_cfg.assets_root_real == os.real_path(assets_root)
	assert runtime_cfg.app_build_cfg.assets_cache_control == 'public, max-age=300'
	assert !os.exists(pid_file)
}

fn test_resolve_multi_server_runtime_config_keeps_single_site_compatibility() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_multi_listener_single_compat_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	worker_entry := os.join_path(temp_dir, 'php-worker.php')
	app_entry := os.join_path(temp_dir, 'app.php')
	event_log := os.join_path(temp_dir, 'logs', 'events.ndjson')
	pid_file := os.join_path(temp_dir, 'run', 'vhttpd.pid')
	os.write_file(worker_entry, '<?php echo "worker";') or { panic(err) }
	os.write_file(app_entry, '<?php echo "app";') or { panic(err) }
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	mut cfg := config.default_vhttpd_config()
	cfg.server.host = '127.0.0.7'
	cfg.server.port = 18181
	cfg.files.event_log = event_log
	cfg.files.pid_file = pid_file
	cfg.php.worker_entry = worker_entry
	cfg.php.app_entry = app_entry
	multi_cfg := server_lifecycle.resolve_multi_server_runtime_config([]string{}, cfg) or {
		panic(err)
	}
	assert multi_cfg.single_mode
	assert multi_cfg.listeners.len == 1
	assert multi_cfg.listeners[0].id == 'default'
	assert multi_cfg.listeners[0].site_id == 'default'
	assert multi_cfg.listeners[0].runtime_cfg.host == '127.0.0.7'
	assert multi_cfg.listeners[0].runtime_cfg.port == 18181
	assert multi_cfg.listeners[0].runtime_cfg.executor_plan.executor.kind() == 'php'
	assert multi_cfg.listeners[0].runtime_cfg.plan_listener_id == 'default'
	assert multi_cfg.listeners[0].runtime_cfg.plan.listeners['default'].port == 18181
}

fn test_resolve_multi_server_runtime_config_builds_listener_bound_sites() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_multi_listener_runtime_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	php_worker := os.join_path(temp_dir, 'php-worker.php')
	php_app := os.join_path(temp_dir, 'project-a.php')
	vjsx_root := os.join_path(temp_dir, 'project-b')
	vjsx_app := os.join_path(vjsx_root, 'app.mts')
	event_log := os.join_path(temp_dir, 'logs', 'events.ndjson')
	pid_file := os.join_path(temp_dir, 'run', 'vhttpd.pid')
	os.mkdir_all(vjsx_root) or { panic(err) }
	os.write_file(php_worker, '<?php echo "worker";') or { panic(err) }
	os.write_file(php_app, '<?php echo "app";') or { panic(err) }
	os.write_file(vjsx_app,
		'export default { async handle() { return { status: 200, body: "ok" }; } };') or {
		panic(err)
	}
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	mut cfg := config.default_vhttpd_config()
	cfg.files.event_log = event_log
	cfg.files.pid_file = pid_file
	cfg.config_path = os.join_path(temp_dir, 'vhttpd.toml')
	cfg.admin.host = '127.0.0.1'
	cfg.admin.port = 19983
	cfg.admin.token = 'admin-secret'
	cfg.listeners = {
		'project_a': config.ListenerConfig{
			host: '127.0.0.1'
			port: 18081
			site: 'project_a'
		}
		'project_b': config.ListenerConfig{
			host: '127.0.0.1'
			port: 18082
			site: 'project_b'
		}
	}
	cfg.sites = {
		'project_a': config.SiteConfig{
			project_root: temp_dir
			executor:     config.ExecutorConfig{
				kind: 'php'
			}
			php:          config.PhpConfig{
				worker_entry: php_worker
				app_entry:    php_app
			}
		}
		'project_b': config.SiteConfig{
			project_root: vjsx_root
			executor:     config.ExecutorConfig{
				kind: 'vjsx'
			}
			vjsx:         config.VjsxConfig{
				app_entry:       './app.mts'
				module_root:     '.'
				runtime_profile: 'node'
				thread_count:    2
			}
		}
	}
	multi_cfg := server_lifecycle.resolve_multi_server_runtime_config([]string{}, cfg) or {
		panic(err)
	}
	assert !multi_cfg.single_mode
	assert multi_cfg.listeners.len == 2
	assert multi_cfg.listeners[0].id == 'project_a'
	assert multi_cfg.listeners[0].site_id == 'project_a'
	assert multi_cfg.listeners[0].runtime_cfg.host == '127.0.0.1'
	assert multi_cfg.listeners[0].runtime_cfg.port == 18081
	assert multi_cfg.listeners[0].runtime_cfg.executor_plan.executor.kind() == 'php'
	assert multi_cfg.listeners[0].runtime_cfg.plan_listener_id == 'project_a'
	assert multi_cfg.listeners[0].runtime_cfg.plan.listeners.len == 3
	assert multi_cfg.listeners[0].site_cfg.php.app_entry == php_app
	assert multi_cfg.listeners[0].runtime_cfg.admin_enabled
	assert multi_cfg.listeners[0].runtime_cfg.admin_port == 19983
	assert multi_cfg.listeners[1].id == 'project_b'
	assert multi_cfg.listeners[1].site_id == 'project_b'
	assert multi_cfg.listeners[1].runtime_cfg.host == '127.0.0.1'
	assert multi_cfg.listeners[1].runtime_cfg.port == 18082
	assert multi_cfg.listeners[1].runtime_cfg.executor_plan.executor.kind() == 'vjsx'
	assert multi_cfg.listeners[1].runtime_cfg.plan_listener_id == 'project_b'
	assert multi_cfg.listeners[1].runtime_cfg.plan.listeners.len == 3
	assert multi_cfg.listeners[1].site_cfg.vjsx.app_entry == vjsx_app
	assert multi_cfg.listeners[1].site_cfg.vjsx.module_root == vjsx_root
	assert !multi_cfg.listeners[1].runtime_cfg.admin_enabled
	assert !os.exists(pid_file)
}

fn test_resolve_multi_server_runtime_config_uses_cli_admin_port_for_owner() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_multi_listener_cli_admin_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	vjsx_root := os.join_path(temp_dir, 'app')
	vjsx_app := os.join_path(vjsx_root, 'app.mts')
	os.mkdir_all(vjsx_root) or { panic(err) }
	os.write_file(vjsx_app,
		'export default { async handle() { return { status: 200, body: "ok" }; } };') or {
		panic(err)
	}
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	mut cfg := config.default_vhttpd_config()
	cfg.config_path = os.join_path(temp_dir, 'vhttpd.toml')
	cfg.admin.port = 0
	cfg.listeners = {
		'a': config.ListenerConfig{
			host: '127.0.0.1'
			port: 18091
			site: 'a'
		}
		'b': config.ListenerConfig{
			host: '127.0.0.1'
			port: 18092
			site: 'b'
		}
	}
	cfg.sites = {
		'a': config.SiteConfig{
			project_root: vjsx_root
			executor:     config.ExecutorConfig{
				kind: 'vjsx'
			}
			vjsx:         config.VjsxConfig{
				app_entry: './app.mts'
			}
		}
		'b': config.SiteConfig{
			project_root: vjsx_root
			executor:     config.ExecutorConfig{
				kind: 'vjsx'
			}
			vjsx:         config.VjsxConfig{
				app_entry: './app.mts'
			}
		}
	}
	multi_cfg := server_lifecycle.resolve_multi_server_runtime_config(['--admin-port', '19991'], cfg) or {
		panic(err)
	}
	assert !multi_cfg.single_mode
	assert multi_cfg.listeners.len == 2
	assert multi_cfg.listeners[0].id == 'a'
	assert multi_cfg.listeners[0].runtime_cfg.admin_enabled
	assert multi_cfg.listeners[0].runtime_cfg.admin_port == 19991
	assert multi_cfg.listeners[1].id == 'b'
	assert !multi_cfg.listeners[1].runtime_cfg.admin_enabled
}

fn test_resolve_multi_server_runtime_config_rejects_unknown_site_binding() {
	mut cfg := config.default_vhttpd_config()
	cfg.listeners = {
		'broken': config.ListenerConfig{
			host: '127.0.0.1'
			port: 19001
			site: 'missing'
		}
	}
	cfg.sites = {
		'other': config.SiteConfig{}
	}
	server_lifecycle.resolve_multi_server_runtime_config([]string{}, cfg) or {
		assert err.msg() == 'multi_listener_unknown_site:broken:missing'
		return
	}
	assert false
}

fn test_site_config_as_vhttpd_config_inherits_global_defaults() {
	mut cfg := config.default_vhttpd_config()
	cfg.executor.kind = 'vjsx'
	cfg.assets.enabled = true
	cfg.assets.prefix = '/shared'
	cfg.assets.root = '/tmp/shared-assets'
	cfg.codex.enabled = true
	cfg.codex.model = 'gpt-5.4'
	cfg.mcp.max_sessions = 77
	site_cfg := config.SiteConfig{
		project_root: '/tmp/project-a'
		vjsx:         config.VjsxConfig{
			app_entry: './app.mts'
		}
	}
	derived := cfg.with_site(site_cfg)
	assert derived.paths.root == '/tmp/project-a'
	assert derived.executor.kind == 'vjsx'
	assert derived.vjsx.app_entry == './app.mts'
	assert derived.assets.enabled
	assert derived.assets.prefix == '/shared'
	assert derived.assets.root == '/tmp/shared-assets'
	assert derived.codex.enabled
	assert derived.codex.model == 'gpt-5.4'
	assert derived.mcp.max_sessions == 77
	assert derived.listeners.len == 0
	assert derived.sites.len == 0
}

fn test_load_vhttpd_config_supports_site_websocket_affinity() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_site_websocket_affinity_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	config_file := os.join_path(temp_dir, 'vhttpd.toml')
	os.write_file(config_file, '
[sites.relay]
host = "0.0.0.0"
port = 19901
executor = "vjsx"
websocket_dispatch = true
websocket_affinity.enabled = true
websocket_affinity.source = "app"
websocket_affinity.key = "serverId"
websocket_affinity.scope = "lane"
websocket_affinity.fallback = "reject"
') or {
		panic(err)
	}
	defer {
		os.rm(config_file) or {}
	}
	cfg := config.load_vhttpd_config(['--config', config_file]) or { panic(err) }
	site := cfg.sites['relay']
	assert site.websocket_affinity.enabled
	assert site.websocket_affinity.source == 'app'
	assert site.websocket_affinity.key == 'serverId'
	assert site.websocket_affinity.scope == 'lane'
	assert site.websocket_affinity.fallback == 'reject'
}

fn test_load_vhttpd_config_supports_site_websocket_actor() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_site_websocket_actor_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	config_file := os.join_path(temp_dir, 'vhttpd.toml')
	os.write_file(config_file, '
[sites.relay]
host = "0.0.0.0"
port = 19901
executor = "vjsx"
websocket_dispatch = true
websocket_actor.enabled = true
websocket_actor.fallback = "reject"
websocket_actor.queue_timeout_ms = 1234
websocket_actor.max_queue_per_key = 77
websocket_actor.events = ["open", "message"]
websocket_actor.sources = [
  { type = "connection_cache" },
  { type = "query", key = "connectionId", class = "conn" },
  { type = "app" },
]
') or {
		panic(err)
	}
	defer {
		os.rm(config_file) or {}
	}
	cfg := config.load_vhttpd_config(['--config', config_file]) or { panic(err) }
	site := cfg.sites['relay']
	assert site.websocket_actor.enabled
	assert site.websocket_actor.fallback == 'reject'
	assert site.websocket_actor.queue_timeout_ms == 1234
	assert site.websocket_actor.max_queue_per_key == 77
	assert site.websocket_actor.events == ['open', 'message']
	assert site.websocket_actor.sources.len == 3
	assert site.websocket_actor.sources[0].typ == 'connection_cache'
	assert site.websocket_actor.sources[1].typ == 'query'
	assert site.websocket_actor.sources[1].key == 'connectionId'
	assert site.websocket_actor.sources[1].class_name == 'conn'
	assert site.websocket_actor.sources[2].typ == 'app'
}

fn test_site_config_as_vhttpd_config_merges_site_websocket_affinity() {
	mut base := config.default_vhttpd_config()
	base.websocket_affinity = config.WebSocketAffinityConfig{
		enabled:  true
		source:   'header'
		key:      'x-session-id'
		scope:    'lane'
		fallback: 'round_robin'
	}
	derived := base.with_site(config.SiteConfig{
		websocket_affinity: config.WebSocketAffinityConfig{
			enabled:  true
			source:   'app'
			key:      'serverId'
			scope:    'lane'
			fallback: 'reject'
		}
	})
	assert derived.websocket_affinity.enabled
	assert derived.websocket_affinity.source == 'app'
	assert derived.websocket_affinity.key == 'serverId'
	assert derived.websocket_affinity.scope == 'lane'
	assert derived.websocket_affinity.fallback == 'reject'
}

fn test_site_config_as_vhttpd_config_merges_site_websocket_actor() {
	mut base := config.default_vhttpd_config()
	base.websocket_actor = config.WebSocketActorConfig{
		enabled:           true
		fallback:          'unkeyed'
		queue_timeout_ms:  1000
		max_queue_per_key: 16
		events:            ['open']
		sources:           [
			config.WebSocketActorSourceConfig{
				typ:        'query'
				key:        'serverId'
				class_name: 'session'
			},
		]
	}
	derived := base.with_site(config.SiteConfig{
		websocket_actor: config.WebSocketActorConfig{
			enabled:           true
			fallback:          'reject'
			queue_timeout_ms:  30000
			max_queue_per_key: 1024
			events:            ['open', 'message', 'close']
			sources:           [
				config.WebSocketActorSourceConfig{
					typ: 'connection_cache'
				},
				config.WebSocketActorSourceConfig{
					typ:        'query'
					key:        'connectionId'
					class_name: 'conn'
				},
			]
		}
	})
	assert derived.websocket_actor.enabled
	assert derived.websocket_actor.fallback == 'reject'
	assert derived.websocket_actor.queue_timeout_ms == 30000
	assert derived.websocket_actor.max_queue_per_key == 1024
	assert derived.websocket_actor.events == ['open', 'message', 'close']
	assert derived.websocket_actor.sources.len == 2
	assert derived.websocket_actor.sources[0].typ == 'connection_cache'
	assert derived.websocket_actor.sources[1].key == 'connectionId'
	assert derived.websocket_actor.sources[1].class_name == 'conn'
}

fn test_resolve_embedded_host_runtime_config_normalizes_paths_and_lane_defaults() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_embedded_host_runtime_test')
	os.mkdir_all(os.join_path(temp_dir, 'sig')) or { panic(err) }
	app_file := os.join_path(temp_dir, 'app.mts')
	os.write_file(app_file, 'export default {};') or { panic(err) }
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	cfg := config.EmbeddedHostRuntimeConfig.resolve(['--app', app_file, '--module-root',
		os.join_path(temp_dir, 'modules'), '--build-root', os.join_path(temp_dir, 'cache'),
		'--signature-root', os.join_path(temp_dir, 'sig'), '--signature-include', '**/*.mts',
		'--signature-exclude', 'tmp/**', '--profile', 'node', '--lanes', '0'], config.EmbeddedHostRuntimeConfig{
		runtime_profile: 'script'
		lane_count:      3
		max_requests:    9
		enable_fs:       true
		enable_process:  true
		enable_network:  true
	}, config.EmbeddedHostCliOverrides{
		app_entry_flag:         '--app'
		module_root_flag:       '--module-root'
		build_root_flag:        '--build-root'
		signature_root_flag:    '--signature-root'
		signature_include_flag: '--signature-include'
		signature_exclude_flag: '--signature-exclude'
		runtime_profile_flag:   '--profile'
		lane_count_flag:        '--lanes'
	}) or { panic(err) }
	assert cfg.app_entry == app_file
	assert cfg.module_root == os.join_path(temp_dir, 'modules')
	assert cfg.build_root == os.join_path(temp_dir, 'cache')
	assert cfg.signature_root == os.join_path(temp_dir, 'sig')
	assert cfg.signature_include == ['**/*.mts']
	assert cfg.signature_exclude == ['tmp/**']
	assert cfg.runtime_profile == 'node'
	assert cfg.lane_count == 1
	assert cfg.max_requests == 9
	assert cfg.enable_fs
	assert cfg.enable_process
	assert cfg.enable_network
}

fn test_shutdown_app_runtime_stops_lifecycle_and_preserves_unowned_pid_file() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_shutdown_runtime_test_${os.getpid()}_${time.now().unix_micro()}')
	os.mkdir_all(temp_dir) or { panic(err) }
	event_log := os.join_path(temp_dir, 'events.ndjson')
	pid_file := os.join_path(temp_dir, 'vhttpd.pid')
	internal_socket := os.join_path(temp_dir, 'internal-admin.sock')
	os.write_file(event_log, '') or { panic(err) }
	os.write_file(pid_file, '${os.getpid()}') or { panic(err) }
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	mut executor_state := &TestShutdownLogicExecutorState{}
	mut app := App{
		control_plane: ControlPlaneRuntime{
			event_log: event_log
		}
		engines:       EngineRuntime{
			primary: &worker.WorkerState{
				logic_executor: TestShutdownLogicExecutor{
					state: executor_state
				}
			}
		}
	}
	app.register_provider_spec(ProviderSpec{
		name:          'test'
		enabled:       true
		has_runtime:   true
		provider:      TestShutdownProvider{}
		handler:       provider.NoopProviderCommandHandler{}
		runtime:       TestShutdownProviderRuntime{}
		lifecycle_ctx: app.build_provider_context('test')
	})
	runtime_cfg := server_lifecycle.ServerRuntimeConfig{
		pid_file:              pid_file
		internal_admin_socket: internal_socket
		executor_plan:         executor.LogicExecutorRuntimePlan{
			executor:            TestShutdownLogicExecutor{
				state: executor_state
			}
			worker_backend_mode: .disabled
			lifecycle:           new_shutdown_test_lifecycle()
			bootstrap:           executor.ExecutorBootstrapState{}
		}
	}
	app.lifecycle.internal_admin.start(mut app, internal_socket) or { panic(err) }
	admin_deadline := time.now().add(3 * time.second)
	for !(os.read_file(event_log) or { '' }).contains('internal_admin.started') {
		assert time.now() < admin_deadline
		time.sleep(time.millisecond)
	}
	app.control_plane.mu.@lock()
	os.write_file(event_log, '') or { panic(err) }
	app.control_plane.mu.unlock()
	shutdown_app_runtime(mut app, runtime_cfg)
	assert executor_state.close_called
	assert os.exists(pid_file)
	assert !os.exists(internal_socket)
	rows := os.read_lines(event_log) or { panic(err) }
	mut non_empty_rows := []string{}
	for row in rows {
		if row.trim_space() != '' {
			non_empty_rows << row
		}
	}
	assert non_empty_rows.len == 3
	assert non_empty_rows[0].contains('"type":"server.stopped"')
	assert non_empty_rows[1].contains('"type":"test.executor.stopped"')
	assert non_empty_rows[2].contains('"type":"test.provider.stopped"')
}

fn test_paseo_relay_example_config_enables_websocket_dispatch() {
	config_path := os.join_path(os.dir(@FILE), '..', 'examples', 'paseo-relay', 'paseo-relay.toml')
	cfg := config.load_vhttpd_config(['--config', config_path]) or { panic(err) }
	assert cfg.worker.websocket_dispatch
	assert !cfg.sites['paseo_relay'].websocket_affinity.enabled
	assert cfg.sites['paseo_relay'].websocket_affinity.source == 'app'
	assert cfg.sites['paseo_relay'].websocket_affinity.key == 'serverId'
	assert cfg.sites['paseo_relay'].websocket_affinity.fallback == 'reject'
	assert cfg.sites['paseo_relay'].websocket_actor.enabled
	assert cfg.sites['paseo_relay'].websocket_actor.sources.len == 3
	assert cfg.sites['paseo_relay'].websocket_actor.sources[0].typ == 'connection_cache'
	assert cfg.sites['paseo_relay'].websocket_actor.sources[1].key == 'connectionId'
	assert cfg.sites['paseo_relay'].websocket_actor.sources[1].class_name == 'conn'
	runtime := server_lifecycle.resolve_multi_server_runtime_config(['--config', config_path], cfg) or {
		panic(err)
	}
	assert runtime.listeners.len == 1
	assert runtime.listeners[0].runtime_cfg.executor_plan.bootstrap.websocket_dispatch_mode
	assert !runtime.listeners[0].site_cfg.websocket_affinity.enabled
	assert runtime.listeners[0].site_cfg.websocket_affinity.key == 'serverId'
	assert runtime.listeners[0].site_cfg.websocket_actor.enabled
	assert runtime.listeners[0].site_cfg.websocket_actor.sources.len == 3
}
