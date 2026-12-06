module main

import executor as exec
import app_bundle
import app_variables
import config as cfg_mod
import upstream.transport
import encoding.base64
import net.http
import os
import time
import ws
import feishu
import json2

struct InprocSnapshotResponse {
	snapshot exec.AdminRuntimeSummary
}

fn inproc_vjsx_test_lane_host_signature(executor InProcVjsxExecutor, _idx int) string {
	return executor.current_source_signature()
}

fn inproc_vjsx_wait_for_signature_refresh(executor InProcVjsxExecutor, previous string, timeout_ms int) bool {
	deadline := time.now().add(time.millisecond * timeout_ms)
	for time.now() < deadline {
		current := executor.current_source_signature()
		if current != '' && current != previous {
			return true
		}
		time.sleep(25 * time.millisecond)
	}
	return false
}

fn test_inproc_vjsx_executor_lane_temp_root_uses_system_temp_cache() {
	config := VjsxRuntimeFacadeConfig{
		app_entry:    '/tmp/demo/hello-handler.mts'
		thread_count: 1
	}
	temp_root := config.lane_temp_root(2, 'sig123')
	assert temp_root.starts_with(os.join_path(os.temp_dir(), 'vhttpd_vjsx'))
	assert temp_root.contains('hello-handler.mts')
	assert temp_root.ends_with('lane_2.vjsxbuild')
	assert !temp_root.contains(config.app_entry + '.lane_2.vjsxbuild')
}

fn test_inproc_vjsx_executor_lane_temp_root_uses_configured_build_root() {
	config := VjsxRuntimeFacadeConfig{
		app_entry:    '/tmp/demo/hello-handler.mts'
		build_root:   '/tmp/custom-vjsx-cache'
		thread_count: 1
	}
	temp_root := config.lane_temp_root(0, 'sig123')
	assert temp_root.starts_with('/tmp/custom-vjsx-cache')
	assert temp_root.ends_with('lane_0.vjsxbuild')
	assert temp_root.contains('.sig123.')
}

fn test_vjsx_runtime_asset_root_prefers_env_override() {
	old_root := os.getenv('VJSX_ASSET_ROOT')
	override := os.join_path(os.temp_dir(), 'vhttpd_vjsx_asset_root_env_test')
	os.setenv('VJSX_ASSET_ROOT', override, true)
	defer {
		if old_root == '' {
			os.unsetenv('VJSX_ASSET_ROOT')
		} else {
			os.setenv('VJSX_ASSET_ROOT', old_root, true)
		}
	}
	assert exec.VjsxHostLoader.asset_root() == override
}

fn test_vjsx_runtime_asset_root_is_empty_without_env_override() {
	old_root := os.getenv('VJSX_ASSET_ROOT')
	os.unsetenv('VJSX_ASSET_ROOT')
	defer {
		if old_root != '' {
			os.setenv('VJSX_ASSET_ROOT', old_root, true)
		}
	}
	assert exec.VjsxHostLoader.asset_root() == ''
}

fn test_inproc_vjsx_executor_source_signature_respects_include_and_exclude_globs() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_vjsx_signature_scope_test')
	os.mkdir_all(os.join_path(temp_dir, 'node_modules')) or { panic(err) }
	app_file := os.join_path(temp_dir, 'app.mts')
	keep_file := os.join_path(temp_dir, 'keep.mts')
	ignore_file := os.join_path(temp_dir, 'ignore.mts')
	dep_file := os.join_path(temp_dir, 'node_modules', 'dep.mts')
	os.write_file(app_file, 'export default function handle(ctx) { return ctx.text("ok"); }\n') or {
		panic(err)
	}
	os.write_file(keep_file, 'export const value = "keep-v1";\n') or { panic(err) }
	os.write_file(ignore_file, 'export const value = "ignore-v1";\n') or { panic(err) }
	os.write_file(dep_file, 'export const value = "dep-v1";\n') or { panic(err) }
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	config := VjsxRuntimeFacadeConfig{
		app_entry:         app_file
		module_root:       temp_dir
		signature_root:    temp_dir
		signature_include: ['**/*.mts']
		signature_exclude: ['ignore.mts']
		thread_count:      1
	}
	sig_before := config.source_signature()
	os.write_file(ignore_file, 'export const value = "ignore-v2";\n') or { panic(err) }
	sig_after_ignored := config.source_signature()
	assert sig_after_ignored == sig_before
	os.write_file(dep_file, 'export const value = "dep-v2";\n') or { panic(err) }
	sig_after_dep := config.source_signature()
	assert sig_after_dep == sig_before
	os.write_file(keep_file, 'export const value = "keep-v2-longer";\n') or { panic(err) }
	sig_after_keep := config.source_signature()
	assert sig_after_keep != sig_before
}

fn test_inproc_vjsx_executor_source_signature_changes_when_file_content_changes_without_size_change() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_vjsx_signature_same_size_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'app.mts')
	helper_file := os.join_path(temp_dir, 'helper.mts')
	os.write_file(app_file, 'export default function handle(ctx) { return ctx.text("ok"); }\n') or {
		panic(err)
	}
	os.write_file(helper_file, 'export const value = "A1";\n') or { panic(err) }
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	config := VjsxRuntimeFacadeConfig{
		app_entry:    app_file
		module_root:  temp_dir
		thread_count: 1
	}
	sig_before := config.source_signature()
	os.write_file(helper_file, 'export const value = "B2";\n') or { panic(err) }
	sig_after := config.source_signature()
	assert sig_after != sig_before
}

fn test_inproc_vjsx_executor_repo_api_demo_handler_runs() {
	app_file := os.join_path(os.dir(@FILE), '..', 'examples', 'vjsx', 'api-demo-handler.mts')
	assert os.exists(app_file)
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    1
		app_entry:       app_file
		module_root:     os.dir(app_file)
		runtime_profile: 'node'
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	req := http.Request{
		method: .get
		url:    '/hello?name=repo-demo'
		host:   'example.test'
	}
	outcome := executor.dispatch_http(mut app, exec.HttpLogicDispatchRequest{
		method:      'GET'
		path:        '/hello?name=repo-demo'
		req:         req
		remote_addr: '127.0.0.1'
		trace_id:    'trace_repo_demo'
		request_id:  'req_repo_demo'
	}) or { panic(err) }
	assert outcome.response.status == 200
	assert outcome.response.body.contains('"kind":"hello"')
	assert outcome.response.body.contains('"name":"repo-demo"')
	assert outcome.response.body.contains('"executor":"vjsx"')
	assert outcome.response.body.contains('"wantsJson":true')
}

fn test_inproc_vjsx_executor_identity_and_lane_bootstrap() {
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    3
		runtime_profile: 'node'
	})
	defer {
		executor.close()
	}
	assert executor.kind() == 'vjsx'
	assert executor.provider() == 'vjsx'
	assert executor.lane_count() == 3
	lanes := executor.lane_snapshot()
	assert lanes[0].id == 'lane_0'
	assert !executor.facade_snapshot().bootstrapped
	assert executor.facade_snapshot().config.runtime_profile == 'node'
}

fn test_inproc_vjsx_executor_methods_are_explicitly_not_ready() {
	mut app := InProcTestApp{}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{})
	defer {
		executor.close()
	}
	req := exec.HttpLogicDispatchRequest{}
	executor.dispatch_http(mut app, req) or {
		assert err.msg() == 'inproc_vjsx_executor_no_lanes'
		return
	}
	assert false
}

fn test_inproc_vjsx_executor_dispatch_http_runs_js_handler() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_vjsx_executor_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'handler.js')
	os.write_file(app_file,
		'globalThis.__vhttpd_handle = (ctx) => { ctx.setHeader("x-test", ctx.method); return ctx.json({ ok: true, path: ctx.path, method: ctx.request.method }, 201); };') or {
		panic(err)
	}
	defer {
		os.rm(app_file) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    1
		app_entry:       app_file
		runtime_profile: 'script'
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	mut req := http.Request{
		method: .post
		url:    '/hello?name=codex'
		host:   'example.test'
		data:   '{"x":1}'
	}
	req.add_custom_header('content-type', 'application/json') or { panic(err) }
	outcome := executor.dispatch_http(mut app, exec.HttpLogicDispatchRequest{
		method:      'POST'
		path:        '/hello?name=codex'
		req:         req
		remote_addr: '127.0.0.1'
		trace_id:    'trace_001'
		request_id:  'req_001'
	}) or { panic(err) }
	assert outcome.kind == .response
	assert outcome.response.status == 201
	assert outcome.response.headers['x-test'] == 'POST'
	assert outcome.response.headers['content-type'] == 'application/json; charset=utf-8'
	assert outcome.response.body.contains('"ok":true')
	assert outcome.response.body.contains('"path":"/hello"')
	assert executor.lane_snapshot()[0].served_requests == 1
	assert executor.facade_snapshot().bootstrapped
}

fn test_inproc_vjsx_executor_dispatch_http_supports_implicit_ctx_response() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_vjsx_executor_ctx_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'handler.js')
	os.write_file(app_file,
		'globalThis.__vhttpd_handle = async (ctx) => { await Promise.resolve(); ctx.status(202); ctx.setHeader("x-flow", "implicit"); ctx.text("hello " + ctx.request.query.name); return null; };') or {
		panic(err)
	}
	defer {
		os.rm(app_file) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    1
		app_entry:       app_file
		runtime_profile: 'script'
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	req := http.Request{
		method: .get
		url:    '/hello?name=codex'
		host:   'example.test'
	}
	outcome := executor.dispatch_http(mut app, exec.HttpLogicDispatchRequest{
		method:      'GET'
		path:        '/hello?name=codex'
		req:         req
		remote_addr: '127.0.0.1'
		trace_id:    'trace_002'
		request_id:  'req_002'
	}) or { panic(err) }
	assert outcome.response.status == 202
	assert outcome.response.headers['x-flow'] == 'implicit'
	assert outcome.response.headers['content-type'] == 'text/plain; charset=utf-8'
	assert outcome.response.body == 'hello codex'
}

fn test_inproc_vjsx_executor_dispatch_http_exposes_runtime_facade() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_vjsx_executor_runtime_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'handler.js')
	os.write_file(app_file,
		'globalThis.__vhttpd_handle = (ctx) => ctx.json({ provider: ctx.runtime.provider, executor: ctx.runtime.executor, laneId: ctx.runtime.laneId, requestId: ctx.runtime.requestId, traceId: ctx.runtime.traceId, runtimeProfile: ctx.runtime.runtimeProfile, threadCount: ctx.runtime.threadCount, request: ctx.runtime.request, capabilities: ctx.runtime.capabilities, method: ctx.runtime.method, path: ctx.runtime.path, nowType: typeof ctx.runtime.now(), queryName: ctx.queryParam("name", "guest") }, 207);') or {
		panic(err)
	}
	defer {
		os.rm(app_file) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    1
		app_entry:       app_file
		runtime_profile: 'script'
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	req := http.Request{
		method: .get
		url:    '/hello?name=codex'
		host:   'example.test'
	}
	outcome := executor.dispatch_http(mut app, exec.HttpLogicDispatchRequest{
		method:      'GET'
		path:        '/hello?name=codex'
		req:         req
		remote_addr: '127.0.0.1'
		trace_id:    'trace_runtime'
		request_id:  'req_runtime'
	}) or { panic(err) }
	assert outcome.response.status == 207
	assert outcome.response.body.contains('"provider":"vjsx"')
	assert outcome.response.body.contains('"executor":"vjsx"')
	assert outcome.response.body.contains('"laneId":"lane_0"')
	assert outcome.response.body.contains('"requestId":"req_runtime"')
	assert outcome.response.body.contains('"traceId":"trace_runtime"')
	assert outcome.response.body.contains('"runtimeProfile":"script"')
	assert outcome.response.body.contains('"threadCount":1')
	assert outcome.response.body.contains('"request":{"id":"req_runtime"')
	assert outcome.response.body.contains('"traceId":"trace_runtime"')
	assert outcome.response.body.contains('"method":"GET"')
	assert outcome.response.body.contains('"path":"/hello"')
	assert outcome.response.body.contains('"url":"/hello"')
	assert outcome.response.body.contains('"capabilities":{"http":true,"stream":false,"websocket":false,"websocketUpstream":false,"fs":false,"process":false,"network":false}')
	assert outcome.response.body.contains('"method":"GET"')
	assert outcome.response.body.contains('"path":"/hello"')
	assert outcome.response.body.contains('"nowType":"number"')
	assert outcome.response.body.contains('"queryName":"codex"')
}

fn test_inproc_vjsx_executor_dispatch_http_exposes_request_environment_facade() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_vjsx_executor_request_env_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'handler.js')
	os.write_file(app_file,
		'globalThis.__vhttpd_handle = (ctx) => ctx.json({ requestId: ctx.requestId, traceId: ctx.traceId, runtimeRequest: ctx.runtime.request, uploads: ctx.request.uploaded_files, requestEnv: { target: ctx.target, href: ctx.href, origin: ctx.origin, scheme: ctx.scheme, host: ctx.host, port: ctx.port, protocolVersion: ctx.protocolVersion, remoteAddr: ctx.remoteAddr, ip: ctx.ip, server: ctx.server } }, 214);') or {
		panic(err)
	}
	defer {
		os.rm(app_file) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    1
		app_entry:       app_file
		runtime_profile: 'script'
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	mut req := http.Request{
		method: .get
		url:    '/hello?name=codex'
		host:   'example.test:8443'
	}
	req.add_custom_header('x-forwarded-proto', 'https') or { panic(err) }
	outcome := executor.dispatch_http(mut app, exec.HttpLogicDispatchRequest{
		method:      'GET'
		path:        '/hello?name=codex'
		req:         req
		remote_addr: '127.0.0.9'
		trace_id:    'trace_request_env'
		request_id:  'req_request_env'
	}) or { panic(err) }
	assert outcome.response.status == 214
	assert outcome.response.body.contains('"requestId":"req_request_env"')
	assert outcome.response.body.contains('"traceId":"trace_request_env"')
	assert outcome.response.body.contains('"uploads":[]')
	assert outcome.response.body.count('"protocolVersion":"1.1"') == 2
	assert outcome.response.body.contains('"target":"/hello?name=codex"')
	assert outcome.response.body.contains('"href":"https://example.test:8443/hello?name=codex"')
	assert outcome.response.body.contains('"origin":"https://example.test:8443"')
	assert outcome.response.body.contains('"scheme":"https"')
	assert outcome.response.body.contains('"host":"example.test"')
	assert outcome.response.body.contains('"port":"8443"')
	assert outcome.response.body.contains('"protocolVersion":"1.1"')
	assert outcome.response.body.contains('"remoteAddr":"127.0.0.9"')
	assert outcome.response.body.contains('"ip":"127.0.0.9"')
	assert outcome.response.body.contains('"server":{')
	assert outcome.response.body.contains('"host":"example.test"')
	assert outcome.response.body.contains('"port":"8443"')
	assert outcome.response.body.contains('"remote_addr":"127.0.0.9"')
	assert outcome.response.body.contains('"url":"/hello?name=codex"')
}

fn test_inproc_vjsx_executor_dispatch_http_exposes_runtime_snapshot() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_vjsx_executor_snapshot_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'handler.js')
	os.write_file(app_file,
		'globalThis.__vhttpd_handle = (ctx) => ctx.json({ snapshot: ctx.runtime.snapshot(), laneId: ctx.runtime.laneId }, 213);') or {
		panic(err)
	}
	defer {
		os.rm(app_file) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    1
		app_entry:       app_file
		runtime_profile: 'script'
	})
	defer {
		executor.close()
	}
	mut app := App{}
	app.engines.primary.worker_backend.queue_capacity = 8
	app.engines.primary.worker_backend.queue_timeout_ms = 25
	mut facade := app.as_facade()
	req := http.Request{
		method: .get
		url:    '/snapshot'
		host:   'example.test'
	}
	outcome := executor.dispatch_http(mut facade, exec.HttpLogicDispatchRequest{
		method:      'GET'
		path:        '/snapshot'
		req:         req
		remote_addr: '127.0.0.1'
		trace_id:    'trace_snapshot'
		request_id:  'req_snapshot'
	}) or { panic(err) }
	assert outcome.response.status == 213
	assert outcome.response.body.contains('"laneId":"lane_0"')
	assert outcome.response.body.contains('"worker_pool":{"pool_size":0')
	assert outcome.response.body.contains('"queue_capacity":8')
	assert outcome.response.body.contains('"queue_timeout_ms":25')
	snapshot := json2.decode[InprocSnapshotResponse](outcome.response.body) or { panic(err) }
	assert snapshot.snapshot.capabilities['http'] or { false }
	assert outcome.response.body.contains('"stats":{')
}

fn test_inproc_vjsx_executor_dispatch_http_exposes_cross_lane_app_snapshot() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_vjsx_executor_cross_lane_snapshot_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'handler.js')
	os.write_file(app_file, 'globalThis.__laneCounter = globalThis.__laneCounter || 0;\n' +
		'globalThis.__vhttpd_handle = (ctx) => {\n' + '  if (ctx.path === "/touch") {\n' +
		'    globalThis.__laneCounter += 1;\n' +
		'    return ctx.json({ laneId: ctx.runtime.laneId, count: globalThis.__laneCounter }, 200);\n' +
		'  }\n' + '  if (ctx.path === "/state") {\n' + '    return ctx.json({\n' +
		'      local: { laneId: ctx.runtime.laneId, count: globalThis.__laneCounter || 0 },\n' +
		'      aggregated: ctx.runtime.snapshot({ scope: "other_lanes", kind: "app" }, null),\n' +
		'    }, 200);\n' + '  }\n' + '  return ctx.notFound({ ok: false });\n' + '};\n' +
		'globalThis.__vhttpd_snapshot_handle = (runtime) => ({ laneId: runtime.laneId, count: globalThis.__laneCounter || 0 });\n') or {
		panic(err)
	}
	defer {
		os.rm(app_file) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    2
		app_entry:       app_file
		runtime_profile: 'script'
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	base_req := http.Request{
		method: .get
		url:    '/touch'
		host:   'example.test'
	}
	first := executor.dispatch_http(mut app, exec.HttpLogicDispatchRequest{
		method:      'GET'
		path:        '/touch'
		req:         base_req
		remote_addr: '127.0.0.1'
		trace_id:    'trace_cross_lane_1'
		request_id:  'req_cross_lane_1'
	}) or { panic(err) }
	second := executor.dispatch_http(mut app, exec.HttpLogicDispatchRequest{
		method:      'GET'
		path:        '/touch'
		req:         base_req
		remote_addr: '127.0.0.1'
		trace_id:    'trace_cross_lane_2'
		request_id:  'req_cross_lane_2'
	}) or { panic(err) }
	assert first.response.status == 200
	assert second.response.status == 200
	assert first.response.body.contains('"laneId":"lane_0"')
	assert second.response.body.contains('"laneId":"lane_1"')
	state_req := http.Request{
		method: .get
		url:    '/state'
		host:   'example.test'
	}
	snapshot_resp := executor.dispatch_http(mut app, exec.HttpLogicDispatchRequest{
		method:      'GET'
		path:        '/state'
		req:         state_req
		remote_addr: '127.0.0.1'
		trace_id:    'trace_cross_lane_state'
		request_id:  'req_cross_lane_state'
	}) or { panic(err) }
	assert snapshot_resp.response.status == 200
	assert snapshot_resp.response.body.contains('"local"')
	assert snapshot_resp.response.body.contains('"scope":"other_lanes"')
	assert snapshot_resp.response.body.contains('"kind":"app"')
	assert snapshot_resp.response.body.contains('"laneId":"lane_0"')
	assert snapshot_resp.response.body.contains('"laneId":"lane_1"')
	assert snapshot_resp.response.body.contains('"count":1')
}

fn test_inproc_vjsx_executor_dispatch_http_supports_ctx_aliases() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_vjsx_executor_alias_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'handler.js')
	os.write_file(app_file,
		'globalThis.__vhttpd_handle = (ctx) => { ctx.header("x-mode", "alias"); return ctx.html("<h1>" + ctx.queryParam("name", "guest") + "</h1>", 203); };') or {
		panic(err)
	}
	defer {
		os.rm(app_file) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    1
		app_entry:       app_file
		runtime_profile: 'script'
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	req := http.Request{
		method: .get
		url:    '/hello?name=codex'
		host:   'example.test'
	}
	outcome := executor.dispatch_http(mut app, exec.HttpLogicDispatchRequest{
		method:      'GET'
		path:        '/hello?name=codex'
		req:         req
		remote_addr: '127.0.0.1'
		trace_id:    'trace_alias'
		request_id:  'req_alias'
	}) or { panic(err) }
	assert outcome.response.status == 203
	assert outcome.response.headers['x-mode'] == 'alias'
	assert outcome.response.headers['content-type'] == 'text/html; charset=utf-8'
	assert outcome.response.body == '<h1>codex</h1>'
}

fn test_inproc_vjsx_executor_dispatch_http_supports_ctx_helper_methods() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_vjsx_executor_helper_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'handler.js')
	os.write_file(app_file,
		'globalThis.__vhttpd_handle = (ctx) => { const payload = ctx.jsonBody({ fallback: true }); if (!ctx.is("POST")) { return ctx.redirect("/expected", 307); } ctx.type("application/vnd.vhttpd+json"); ctx.setHeader("x-remove-me", "1"); ctx.removeHeader("x-remove-me"); if (ctx.hasHeader("content-type")) { ctx.setHeader("x-seen-content-type", "yes"); } return ctx.ok({ ok: true, code: ctx.code(209).response.status, bodyName: payload.name, requestId: ctx.runtime.request.id, runtimeProfile: ctx.runtime.runtimeProfile, fsEnabled: ctx.runtime.capabilities.fs }); };') or {
		panic(err)
	}
	defer {
		os.rm(app_file) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    1
		app_entry:       app_file
		runtime_profile: 'node'
		enable_fs:       true
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	mut req := http.Request{
		method: .post
		url:    '/helpers'
		host:   'example.test'
		data:   '{"name":"codex"}'
	}
	req.add_custom_header('content-type', 'application/json') or { panic(err) }
	outcome := executor.dispatch_http(mut app, exec.HttpLogicDispatchRequest{
		method:      'POST'
		path:        '/helpers'
		req:         req
		remote_addr: '127.0.0.1'
		trace_id:    'trace_helper'
		request_id:  'req_helper'
	}) or { panic(err) }
	assert outcome.response.status == 200
	assert outcome.response.headers['content-type'] == 'application/vnd.vhttpd+json'
	assert outcome.response.headers['x-seen-content-type'] == 'yes'
	assert outcome.response.headers['x-remove-me'] == ''
	assert outcome.response.body.contains('"ok":true')
	assert outcome.response.body.contains('"bodyName":"codex"')
	assert outcome.response.body.contains('"requestId":"req_helper"')
	assert outcome.response.body.contains('"runtimeProfile":"node"')
	assert outcome.response.body.contains('"fsEnabled":true')
}

fn test_inproc_vjsx_executor_dispatch_http_supports_semantic_response_helpers() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_vjsx_executor_semantic_helper_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'handler.js')
	os.write_file(app_file,
		'globalThis.__vhttpd_handle = (ctx) => { const mode = ctx.queryParam("mode", "created"); if (mode === "created") return ctx.created({ ok: true, requestId: ctx.requestId }); if (mode === "accepted") return ctx.accepted({ queued: true }); if (mode === "empty") return ctx.noContent(); if (mode === "bad") return ctx.badRequest({ error: "invalid" }); if (mode === "unprocessable") return ctx.unprocessableEntity({ error: "unprocessable" }); if (mode === "problem") return ctx.problem(409, "Conflict", "version mismatch", { error_class: "conflict", title: "ignored" }); return ctx.notFound("missing"); };') or {
		panic(err)
	}
	defer {
		os.rm(app_file) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    1
		app_entry:       app_file
		runtime_profile: 'script'
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	modes := {
		'created':       201
		'accepted':      202
		'empty':         204
		'bad':           400
		'unprocessable': 422
		'problem':       409
		'missing':       404
	}
	for mode, expected_status in modes {
		req := http.Request{
			method: .get
			url:    '/semantic?mode=${mode}'
			host:   'example.test'
		}
		outcome := executor.dispatch_http(mut app, exec.HttpLogicDispatchRequest{
			method:      'GET'
			path:        '/semantic?mode=${mode}'
			req:         req
			remote_addr: '127.0.0.1'
			trace_id:    'trace_${mode}'
			request_id:  'req_${mode}'
		}) or { panic(err) }
		assert outcome.response.status == expected_status
		match mode {
			'created' {
				assert outcome.response.headers['content-type'] == 'application/json; charset=utf-8'
				assert outcome.response.body.contains('"ok":true')
				assert outcome.response.body.contains('"requestId":"req_created"')
			}
			'accepted' {
				assert outcome.response.headers['content-type'] == 'application/json; charset=utf-8'
				assert outcome.response.body.contains('"queued":true')
			}
			'empty' {
				assert outcome.response.headers['content-type'] == ''
				assert outcome.response.body == ''
			}
			'bad' {
				assert outcome.response.headers['content-type'] == 'application/json; charset=utf-8'
				assert outcome.response.body.contains('"error":"invalid"')
			}
			'unprocessable' {
				assert outcome.response.headers['content-type'] == 'application/json; charset=utf-8'
				assert outcome.response.body.contains('"error":"unprocessable"')
			}
			'problem' {
				assert outcome.response.headers['content-type'] == 'application/problem+json; charset=utf-8'
				assert outcome.response.body.contains('"status":409')
				assert outcome.response.body.contains('"title":"Conflict"')
				assert outcome.response.body.contains('"detail":"version mismatch"')
				assert outcome.response.body.contains('"error_class":"conflict"')
				assert !outcome.response.body.contains('"title":"ignored"')
			}
			else {
				assert outcome.response.headers['content-type'] == 'text/plain; charset=utf-8'
				assert outcome.response.body == 'missing'
			}
		}
	}
}

fn test_inproc_vjsx_executor_dispatch_http_supports_typed_request_helpers() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_vjsx_executor_typed_helper_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'handler.js')
	os.write_file(app_file,
		'globalThis.__vhttpd_handle = (ctx) => ctx.json({ requestId: ctx.requestId, traceId: ctx.traceId, queryLimit: ctx.queryInt("limit", 0), queryDebug: ctx.queryBool("debug", false), cookieSid: ctx.cookie("sid", "none"), retryCount: ctx.headerInt("x-retry-count", 0), dryRun: ctx.headerBool("x-dry-run", false), bodyText: ctx.bodyText("empty"), bodyJsonName: ctx.jsonBody({ name: "fallback" }).name, capabilityHttp: ctx.runtime.capabilities.http, capabilityStream: ctx.runtime.capabilities.stream }, 211);') or {
		panic(err)
	}
	defer {
		os.rm(app_file) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    1
		app_entry:       app_file
		runtime_profile: 'script'
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	mut req := http.Request{
		method: .post
		url:    '/typed?limit=7&debug=true'
		host:   'example.test'
		data:   '{"name":"codex"}'
	}
	req.add_custom_header('content-type', 'application/json') or { panic(err) }
	req.add_custom_header('x-retry-count', '3') or { panic(err) }
	req.add_custom_header('x-dry-run', 'yes') or { panic(err) }
	req.add_custom_header('cookie', 'sid=abc123') or { panic(err) }
	outcome := executor.dispatch_http(mut app, exec.HttpLogicDispatchRequest{
		method:      'POST'
		path:        '/typed?limit=7&debug=true'
		req:         req
		remote_addr: '127.0.0.1'
		trace_id:    'trace_typed'
		request_id:  'req_typed'
	}) or { panic(err) }
	assert outcome.response.status == 211
	assert outcome.response.body.contains('"requestId":"req_typed"')
	assert outcome.response.body.contains('"traceId":"trace_typed"')
	assert outcome.response.body.contains('"queryLimit":7')
	assert outcome.response.body.contains('"queryDebug":true')
	assert outcome.response.body.contains('"cookieSid":"abc123"')
	assert outcome.response.body.contains('"retryCount":3')
	assert outcome.response.body.contains('"dryRun":true')
	assert outcome.response.body.contains('"bodyText":"{\\"name\\":\\"codex\\"}"')
	assert outcome.response.body.contains('"bodyJsonName":"codex"')
	assert outcome.response.body.contains('"capabilityHttp":true')
	assert outcome.response.body.contains('"capabilityStream":false')
}

fn test_inproc_vjsx_executor_dispatch_http_supports_request_negotiation_helpers() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_vjsx_executor_negotiation_helper_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'handler.js')
	os.write_file(app_file,
		'globalThis.__vhttpd_handle = (ctx) => ctx.json({ contentType: ctx.contentType(), isJson: ctx.isJson(), isHtml: ctx.isHtml(), accepts: ctx.accepts("application/json", "text/html"), acceptsList: ctx.accepts(), wantsJson: ctx.wantsJson(), wantsHtml: ctx.wantsHtml() }, 215);') or {
		panic(err)
	}
	defer {
		os.rm(app_file) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    1
		app_entry:       app_file
		runtime_profile: 'script'
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	mut req := http.Request{
		method: .post
		url:    '/negotiate'
		host:   'example.test'
		data:   '{"name":"codex"}'
	}
	req.add_custom_header('content-type', 'application/merge-patch+json; charset=utf-8') or {
		panic(err)
	}
	req.add_custom_header('accept', 'text/html, application/json;q=0.9') or { panic(err) }
	outcome := executor.dispatch_http(mut app, exec.HttpLogicDispatchRequest{
		method:      'POST'
		path:        '/negotiate'
		req:         req
		remote_addr: '127.0.0.1'
		trace_id:    'trace_negotiate'
		request_id:  'req_negotiate'
	}) or { panic(err) }
	assert outcome.response.status == 215
	assert outcome.response.body.contains('"contentType":"application/merge-patch+json"')
	assert outcome.response.body.contains('"isJson":true')
	assert outcome.response.body.contains('"isHtml":false')
	assert outcome.response.body.contains('"accepts":"application/json"')
	assert outcome.response.body.contains('"acceptsList":["text/html","application/json"]')
	assert outcome.response.body.contains('"wantsJson":true')
	assert outcome.response.body.contains('"wantsHtml":true')
}

fn test_inproc_vjsx_executor_runtime_emit_writes_event_log() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_vjsx_executor_emit_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'handler.js')
	event_log := os.join_path(temp_dir, 'events.ndjson')
	os.write_file(app_file,
		'globalThis.__vhttpd_handle = (ctx) => { const emitted = ctx.runtime.emit("unit.test", { feature: "emit", count: 2 }); return ctx.json({ emitted }, 212); };') or {
		panic(err)
	}
	defer {
		os.rm(app_file) or {}
		os.rm(event_log) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    1
		app_entry:       app_file
		runtime_profile: 'script'
	})
	defer {
		executor.close()
	}
	mut app := App{
		control_plane: ControlPlaneRuntime{
			event_log: event_log
		}
	}
	mut facade := app.as_facade()
	req := http.Request{
		method: .get
		url:    '/emit'
		host:   'example.test'
	}
	outcome := executor.dispatch_http(mut facade, exec.HttpLogicDispatchRequest{
		method:      'GET'
		path:        '/emit'
		req:         req
		remote_addr: '127.0.0.1'
		trace_id:    'trace_emit'
		request_id:  'req_emit'
	}) or { panic(err) }
	assert outcome.response.status == 212
	assert outcome.response.body.contains('"emitted":true')
	log_text := os.read_file(event_log) or { panic(err) }
	assert log_text.contains('"type":"vjsx.unit.test"')
	assert log_text.contains('"feature":"emit"')
	assert log_text.contains('"count":"2"')
	assert log_text.contains('"request_id":"req_emit"')
	assert log_text.contains('"trace_id":"trace_emit"')
	assert log_text.contains('"executor":"vjsx"')
	assert log_text.contains('"lane_id":"lane_0"')
}

fn test_inproc_vjsx_executor_dispatch_http_supports_redirect_helper() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_vjsx_executor_redirect_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'handler.js')
	os.write_file(app_file, 'globalThis.__vhttpd_handle = (ctx) => ctx.redirect("/moved", 308);') or {
		panic(err)
	}
	defer {
		os.rm(app_file) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    1
		app_entry:       app_file
		runtime_profile: 'script'
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	req := http.Request{
		method: .get
		url:    '/redirect'
		host:   'example.test'
	}
	outcome := executor.dispatch_http(mut app, exec.HttpLogicDispatchRequest{
		method:      'GET'
		path:        '/redirect'
		req:         req
		remote_addr: '127.0.0.1'
		trace_id:    'trace_redirect'
		request_id:  'req_redirect'
	}) or { panic(err) }
	assert outcome.response.status == 308
	assert outcome.response.headers['location'] == '/moved'
	assert outcome.response.headers['content-type'] == 'text/plain; charset=utf-8'
	assert outcome.response.body == ''
}

fn test_inproc_vjsx_executor_dispatch_http_supports_typescript_module_entry() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_vjsx_executor_ts_test')
	asset_root := os.join_path(temp_dir, 'empty-asset-root')
	os.mkdir_all(temp_dir) or { panic(err) }
	os.mkdir_all(asset_root) or { panic(err) }
	app_file := os.join_path(temp_dir, 'handler.mts')
	os.write_file(app_file,
		'function handler(ctx) { return { status: 206, headers: { "content-type": "application/json; charset=utf-8" }, body: JSON.stringify({ ok: true, message: "hello " + ctx.queryParam("name", "guest"), laneId: ctx.runtime.laneId }) }; }\nglobalThis.__vhttpd_handle = handler;\nexport default handler;\n') or {
		panic(err)
	}
	old_asset_root := os.getenv('VJSX_ASSET_ROOT')
	os.setenv('VJSX_ASSET_ROOT', asset_root, true)
	defer {
		if old_asset_root == '' {
			os.unsetenv('VJSX_ASSET_ROOT')
		} else {
			os.setenv('VJSX_ASSET_ROOT', old_asset_root, true)
		}
		os.rmdir_all(temp_dir) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    1
		app_entry:       app_file
		runtime_profile: 'node'
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	req := http.Request{
		method: .get
		url:    '/hello?name=typescript'
		host:   'example.test'
	}
	outcome := executor.dispatch_http(mut app, exec.HttpLogicDispatchRequest{
		method:      'GET'
		path:        '/hello?name=typescript'
		req:         req
		remote_addr: '127.0.0.1'
		trace_id:    'trace_ts'
		request_id:  'req_ts'
	}) or { panic(err) }
	assert outcome.response.status == 206
	assert outcome.response.body.contains('"ok":true')
	assert outcome.response.body.contains('"message":"hello typescript"')
	assert outcome.response.body.contains('"laneId":"lane_0"')
}

fn test_inproc_vjsx_executor_prefers_module_exports_over_compat_global_handle() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_vjsx_executor_export_priority_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'handler.mjs')
	os.write_file(app_file,
		'globalThis.__vhttpd_handle = () => ({ status: 500, headers: { "content-type": "text/plain; charset=utf-8" }, body: "compat-global" });\nexport const handle = () => ({ status: 208, headers: { "content-type": "text/plain; charset=utf-8", "x-entry": "export-handle" }, body: "module-export" });\n') or {
		panic(err)
	}
	defer {
		os.rm(app_file) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    1
		app_entry:       app_file
		runtime_profile: 'node'
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	req := http.Request{
		method: .get
		url:    '/entry'
		host:   'example.test'
	}
	outcome := executor.dispatch_http(mut app, exec.HttpLogicDispatchRequest{
		method:      'GET'
		path:        '/entry'
		req:         req
		remote_addr: '127.0.0.1'
		trace_id:    'trace_export'
		request_id:  'req_export'
	}) or { panic(err) }
	assert outcome.response.status == 208
	assert outcome.response.headers['x-entry'] == 'export-handle'
	assert outcome.response.body == 'module-export'
}

fn test_inproc_vjsx_executor_lane_round_robin_and_health_tracking() {
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count: 2
		app_entry:    'app/main.ts'
	})
	defer {
		executor.close()
	}
	executor.bootstrap_placeholder() or { assert false }
	first := executor.select_next_lane() or { panic(err) }
	second := executor.select_next_lane() or { panic(err) }
	assert first.id == 'lane_0'
	assert second.id == 'lane_1'
	executor.select_next_lane() or { assert err.msg() == 'inproc_vjsx_executor_no_available_lane' }
	executor.record_lane_error('lane_0', 'boom')
	executor.release_lane('lane_0')
	executor.record_lane_success('lane_1')
	executor.release_lane('lane_1')
	next := executor.select_next_lane() or { panic(err) }
	assert next.id == 'lane_0'
	executor.release_lane('lane_0')
	snapshot := executor.lane_snapshot()
	assert snapshot[0].healthy == false
	assert snapshot[0].dirty == true
	assert snapshot[0].last_error == 'boom'
	assert snapshot[1].served_requests == 1
	assert snapshot[1].healthy == true
	assert snapshot[1].dirty == false
	assert snapshot[0].inflight == 0
	assert snapshot[1].inflight == 0
}

fn test_inproc_vjsx_executor_rebuilds_lane_host_when_source_signature_changes() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_vjsx_signature_rebuild_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'app.mts')
	helper_file := os.join_path(temp_dir, 'helper.mts')
	os.write_file(helper_file, 'export const message = "v1";\n') or { panic(err) }
	os.write_file(app_file,
		'import { message } from "./helper.mts";\nexport default function handle(ctx) { return ctx.text(message, 200); }\n') or {
		panic(err)
	}
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    1
		app_entry:       app_file
		module_root:     temp_dir
		runtime_profile: 'node'
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	req := http.Request{
		method: .get
		url:    '/hello'
		host:   'example.test'
	}
	first := executor.dispatch_http(mut app, exec.HttpLogicDispatchRequest{
		method:      'GET'
		path:        '/hello'
		req:         req
		remote_addr: '127.0.0.1'
		trace_id:    'trace_signature_rebuild_1'
		request_id:  'req_signature_rebuild_1'
	}) or { panic(err) }
	assert first.response.body == 'v1'
	first_signature := inproc_vjsx_test_lane_host_signature(executor, 0)
	assert first_signature != ''
	os.write_file(helper_file, 'export const message = "v2";\n') or { panic(err) }
	assert inproc_vjsx_wait_for_signature_refresh(executor, first_signature, 1500)
	second := executor.dispatch_http(mut app, exec.HttpLogicDispatchRequest{
		method:      'GET'
		path:        '/hello'
		req:         req
		remote_addr: '127.0.0.1'
		trace_id:    'trace_signature_rebuild_2'
		request_id:  'req_signature_rebuild_2'
	}) or { panic(err) }
	assert second.response.body == 'v2'
	second_signature := inproc_vjsx_test_lane_host_signature(executor, 0)
	assert second_signature != ''
	assert second_signature != first_signature
}

fn test_inproc_vjsx_executor_rebuilds_lane_host_when_mjs_dependency_changes_without_size_change() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_vjsx_signature_rebuild_mjs_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'app.mts')
	helper_file := os.join_path(temp_dir, 'thread-task-commands.mjs')
	os.write_file(helper_file, 'export function renderValue() { return "old-value"; }\n') or {
		panic(err)
	}
	os.write_file(app_file,
		'import { renderValue } from "./thread-task-commands.mjs";\nexport default function handle(ctx) { return ctx.text(renderValue(), 200); }\n') or {
		panic(err)
	}
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    1
		app_entry:       app_file
		module_root:     temp_dir
		runtime_profile: 'node'
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	req := http.Request{
		method: .get
		url:    '/mjs'
		host:   'example.test'
	}
	first := executor.dispatch_http(mut app, exec.HttpLogicDispatchRequest{
		method:      'GET'
		path:        '/mjs'
		req:         req
		remote_addr: '127.0.0.1'
		trace_id:    'trace_signature_rebuild_mjs_1'
		request_id:  'req_signature_rebuild_mjs_1'
	}) or { panic(err) }
	assert first.response.body == 'old-value'
	first_signature := inproc_vjsx_test_lane_host_signature(executor, 0)
	assert first_signature != ''
	os.write_file(helper_file, 'export function renderValue() { return "new-value"; }\n') or {
		panic(err)
	}
	assert inproc_vjsx_wait_for_signature_refresh(executor, first_signature, 1500)
	second := executor.dispatch_http(mut app, exec.HttpLogicDispatchRequest{
		method:      'GET'
		path:        '/mjs'
		req:         req
		remote_addr: '127.0.0.1'
		trace_id:    'trace_signature_rebuild_mjs_2'
		request_id:  'req_signature_rebuild_mjs_2'
	}) or { panic(err) }
	assert second.response.body == 'new-value'
	second_signature := inproc_vjsx_test_lane_host_signature(executor, 0)
	assert second_signature != ''
	assert second_signature != first_signature
}

fn test_inproc_vjsx_executor_lane_error_marks_dirty_and_recovers_after_source_fix() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_vjsx_lane_recover_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'app.mts')
	state_file := os.join_path(temp_dir, 'state.mts')
	os.write_file(state_file, 'export const mode = "boom";\n') or { panic(err) }
	os.write_file(app_file,
		'import { mode } from "./state.mts";\nexport default function handle() { if (mode === "boom") { throw new Error("boom"); } return { status: 200, headers: { "content-type": "text/plain; charset=utf-8" }, body: "mode:" + mode }; }\n') or {
		panic(err)
	}
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    1
		app_entry:       app_file
		module_root:     temp_dir
		runtime_profile: 'node'
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	req := http.Request{
		method: .get
		url:    '/recover'
		host:   'example.test'
	}
	mut first_err := ''
	executor.dispatch_http(mut app, exec.HttpLogicDispatchRequest{
		method:      'GET'
		path:        '/recover'
		req:         req
		remote_addr: '127.0.0.1'
		trace_id:    'trace_lane_recover_1'
		request_id:  'req_lane_recover_1'
	}) or { first_err = err.msg() }
	assert first_err.starts_with('inproc_vjsx_executor_handler_failed:')
	snapshot_after_error := executor.lane_snapshot()
	assert snapshot_after_error[0].healthy == false
	assert snapshot_after_error[0].dirty == true
	assert snapshot_after_error[0].last_error.contains('boom')
	os.write_file(state_file, 'export const mode = "ok";\n') or { panic(err) }
	recovered := executor.dispatch_http(mut app, exec.HttpLogicDispatchRequest{
		method:      'GET'
		path:        '/recover'
		req:         req
		remote_addr: '127.0.0.1'
		trace_id:    'trace_lane_recover_2'
		request_id:  'req_lane_recover_2'
	}) or { panic(err) }
	assert recovered.response.body == 'mode:ok'
	snapshot_after_recover := executor.lane_snapshot()
	assert snapshot_after_recover[0].healthy == true
	assert snapshot_after_recover[0].dirty == false
	assert snapshot_after_recover[0].last_error == ''
}

fn inproc_vjsx_release_lane_after_delay(executor InProcVjsxExecutor, lane_id string, delay_ms int) {
	time.sleep(delay_ms * time.millisecond)
	executor.release_lane(lane_id)
}

fn test_inproc_vjsx_executor_acquire_next_lane_waits_for_release() {
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count: 1
		app_entry:    'app/main.ts'
	})
	defer {
		executor.close()
	}
	executor.bootstrap_placeholder() or { assert false }
	first := executor.select_next_lane() or { panic(err) }
	assert first.id == 'lane_0'
	releaser := spawn inproc_vjsx_release_lane_after_delay(executor, first.id, 20)
	waited := executor.acquire_next_lane(200) or { panic(err) }
	assert waited.id == 'lane_0'
	executor.release_lane(waited.id)
	releaser.wait()
	snapshot := executor.lane_snapshot()
	assert snapshot[0].inflight == 0
}

fn test_inproc_vjsx_executor_websocket_affinity_sticks_same_key_to_same_lane() {
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:       2
		app_entry:          'app/main.ts'
		websocket_affinity: cfg_mod.WebSocketAffinityConfig{
			enabled:  true
			source:   'query'
			key:      'serverId'
			scope:    'lane'
			fallback: 'reject'
		}
	})
	defer {
		executor.close()
	}
	executor.bootstrap_placeholder() or { assert false }
	first, first_key := executor.acquire_websocket_lane(transport.WorkerWebSocketFrame{
		id:    'conn_a'
		event: 'open'
		query: {
			'serverId': 'srv_same'
		}
	}) or { panic(err) }
	assert first_key == 'srv_same'
	executor.release_lane(first.id)
	executor.release_websocket_affinity_key(first_key)
	second, second_key := executor.acquire_websocket_lane(transport.WorkerWebSocketFrame{
		id:    'conn_b'
		event: 'open'
		query: {
			'serverId': 'srv_same'
		}
	}) or { panic(err) }
	assert second_key == 'srv_same'
	assert second.id == first.id
	executor.release_lane(second.id)
	executor.release_websocket_connection_affinity(transport.WorkerWebSocketFrame{
		id: 'conn_a'
	})
	executor.release_websocket_connection_affinity(transport.WorkerWebSocketFrame{
		id: 'conn_b'
	})
}

fn test_inproc_vjsx_executor_websocket_affinity_can_use_header_source() {
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:       2
		app_entry:          'app/main.ts'
		websocket_affinity: cfg_mod.WebSocketAffinityConfig{
			enabled:  true
			source:   'header'
			key:      'x-session-id'
			scope:    'lane'
			fallback: 'reject'
		}
	})
	defer {
		executor.close()
	}
	executor.bootstrap_placeholder() or { assert false }
	lane, affinity_key := executor.acquire_websocket_lane(transport.WorkerWebSocketFrame{
		id:      'conn_header'
		event:   'open'
		headers: {
			'X-Session-Id': 'session_123'
		}
	}) or { panic(err) }
	assert affinity_key == 'session_123'
	assert lane.id == 'lane_0'
	executor.release_lane(lane.id)
	executor.release_websocket_affinity_key(affinity_key)
	executor.release_websocket_connection_affinity(transport.WorkerWebSocketFrame{
		id: 'conn_header'
	})
}

fn test_inproc_vjsx_executor_websocket_affinity_migration_keeps_existing_lane() {
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:       4
		app_entry:          'app/main.ts'
		websocket_affinity: cfg_mod.WebSocketAffinityConfig{
			enabled:  true
			source:   'query'
			key:      'serverId'
			scope:    'lane'
			fallback: 'reject'
		}
	})
	defer {
		executor.close()
	}
	executor.bootstrap_placeholder() or { assert false }
	lane, affinity_key := executor.acquire_websocket_lane(transport.WorkerWebSocketFrame{
		id:    'conn_migrate'
		event: 'open'
		query: {
			'serverId': 'srv_hot'
		}
	}) or { panic(err) }
	old_lane := lane.id
	assert affinity_key == 'srv_hot'
	executor.release_lane(old_lane)
	executor.migrate_websocket_connection_affinity(transport.WorkerWebSocketFrame{
		id: 'conn_migrate'
	}, 'conn_migrate_key', old_lane)
	migrated, _ := executor.acquire_websocket_lane(transport.WorkerWebSocketFrame{
		id:    'conn_migrate'
		event: 'message'
	}) or { panic(err) }
	assert migrated.id == old_lane
	executor.release_lane(migrated.id)
	executor.release_websocket_connection_affinity(transport.WorkerWebSocketFrame{
		id: 'conn_migrate'
	})
}

fn test_inproc_vjsx_executor_websocket_affinity_rejects_missing_key_when_configured() {
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:       2
		app_entry:          'app/main.ts'
		websocket_affinity: cfg_mod.WebSocketAffinityConfig{
			enabled:  true
			source:   'query'
			key:      'serverId'
			scope:    'lane'
			fallback: 'reject'
		}
	})
	defer {
		executor.close()
	}
	executor.bootstrap_placeholder() or { assert false }
	executor.acquire_websocket_lane(transport.WorkerWebSocketFrame{
		id:    'conn_missing'
		event: 'open'
	}) or {
		assert err.msg() == 'inproc_vjsx_executor_websocket_affinity_key_missing'
		return
	}
	assert false
}

fn test_inproc_vjsx_executor_websocket_affinity_releases_key_when_lane_acquire_fails() {
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:       1
		app_entry:          'app/main.ts'
		websocket_affinity: cfg_mod.WebSocketAffinityConfig{
			enabled:  true
			source:   'query'
			key:      'serverId'
			scope:    'lane'
			fallback: 'reject'
		}
	})
	defer {
		executor.close()
	}
	executor.bootstrap_placeholder() or { assert false }
	lane := executor.select_next_lane() or { panic(err) }
	executor.acquire_websocket_lane(transport.WorkerWebSocketFrame{
		id:    'conn_busy'
		event: 'open'
		query: {
			'serverId': 'srv_busy'
		}
	}) or { assert err.msg() == 'inproc_vjsx_executor_no_available_lane' }
	executor.release_lane(lane.id)
	again, again_key := executor.acquire_websocket_lane(transport.WorkerWebSocketFrame{
		id:    'conn_again'
		event: 'open'
		query: {
			'serverId': 'srv_busy'
		}
	}) or { panic(err) }
	assert again_key == 'srv_busy'
	executor.release_lane(again.id)
	executor.release_websocket_affinity_key(again_key)
	executor.release_websocket_connection_affinity(transport.WorkerWebSocketFrame{
		id: 'conn_again'
	})
}

fn test_inproc_vjsx_executor_websocket_actor_resolves_query_source_and_connection_cache() {
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    2
		app_entry:       'app/main.ts'
		websocket_actor: cfg_mod.WebSocketActorConfig{
			enabled:           true
			fallback:          'reject'
			queue_timeout_ms:  30000
			max_queue_per_key: 128
			events:            ['open', 'message', 'close']
			sources:           [
				cfg_mod.WebSocketActorSourceConfig{
					typ: 'connection_cache'
				},
				cfg_mod.WebSocketActorSourceConfig{
					typ:        'query'
					key:        'connectionId'
					class_name: 'conn'
				},
			]
		}
	})
	defer {
		executor.close()
	}
	open_actor := executor.resolve_websocket_actor(transport.WorkerWebSocketFrame{
		id:    'conn_actor_open'
		event: 'open'
		query: {
			'connectionId': 'abc123'
		}
	}) or { panic(err) }
	assert open_actor.key == 'abc123'
	assert open_actor.class_name == 'conn'
	assert open_actor.persist
	executor.cache_websocket_actor(transport.WorkerWebSocketFrame{
		id: 'conn_actor_open'
	}, open_actor.key, open_actor.class_name)
	cached_actor := executor.resolve_websocket_actor(transport.WorkerWebSocketFrame{
		id:    'conn_actor_open'
		event: 'message'
	}) or { panic(err) }
	assert cached_actor.key == 'abc123'
	assert cached_actor.class_name == 'conn'
	executor.release_websocket_actor(transport.WorkerWebSocketFrame{
		id: 'conn_actor_open'
	})
}

fn test_inproc_vjsx_executor_websocket_actor_dispatch_caches_and_releases_connection_key() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_websocket_actor_dispatch_cache_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'app.mts')
	os.write_file(app_file, '
export function websocket_actor(frame) {
  return frame.query && frame.query.connectionId
    ? { key: frame.query.connectionId, class: "conn", persist: true }
    : null;
}

export default {
  websocket(_frame) {
    return { accepted: true, commands: [] };
  },
};
') or {
		panic(err)
	}
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    2
		app_entry:       app_file
		module_root:     temp_dir
		build_root:      os.join_path(temp_dir, 'build')
		websocket_actor: cfg_mod.WebSocketActorConfig{
			enabled:           true
			fallback:          'reject'
			queue_timeout_ms:  30000
			max_queue_per_key: 128
			events:            ['open', 'message', 'close']
			sources:           [
				cfg_mod.WebSocketActorSourceConfig{
					typ: 'connection_cache'
				},
				cfg_mod.WebSocketActorSourceConfig{
					typ: 'app'
				},
			]
		}
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	open_resp := executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		id:    'conn_actor_cache'
		event: 'open'
		query: {
			'connectionId': 'cached_1'
		}
	}) or { panic(err) }
	assert open_resp.accepted
	msg_resp := executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		id:    'conn_actor_cache'
		event: 'message'
		data:  'hello'
	}) or { panic(err) }
	assert msg_resp.accepted
	close_resp := executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		id:    'conn_actor_cache'
		event: 'close'
		code:  1000
	}) or { panic(err) }
	assert close_resp.accepted
}

fn test_inproc_vjsx_executor_websocket_actor_app_hook_rejects_async_handler() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_websocket_actor_async_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'app.mts')
	os.write_file(app_file, '
export function websocket_actor(frame) {
  return Promise.resolve({ key: frame.query.connectionId, class: "conn" });
}

export default {
  websocket(_frame) {
    return { accepted: true, commands: [] };
  },
};
') or {
		panic(err)
	}
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    1
		app_entry:       app_file
		module_root:     temp_dir
		build_root:      os.join_path(temp_dir, 'build')
		websocket_actor: cfg_mod.WebSocketActorConfig{
			enabled:           true
			fallback:          'reject'
			queue_timeout_ms:  30000
			max_queue_per_key: 128
			events:            ['open']
			sources:           [
				cfg_mod.WebSocketActorSourceConfig{
					typ: 'app'
				},
			]
		}
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		id:    'conn_actor_async'
		event: 'open'
		query: {
			'connectionId': 'async_1'
		}
	}) or {
		assert err.msg() == 'inproc_vjsx_executor_websocket_actor_async_not_supported'
		return
	}
	assert false
}

fn test_inproc_vjsx_executor_bootstrap_requires_app_entry() {
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count: 1
	})
	defer {
		executor.close()
	}
	executor.bootstrap_placeholder() or {
		assert err.msg() == 'inproc_vjsx_executor_missing_app_entry'
		assert executor.facade_snapshot().last_error == 'inproc_vjsx_executor_missing_app_entry'
		return
	}
	assert false
}

fn test_inproc_vjsx_executor_dispatch_websocket_upstream_supports_named_export_handler() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_vjsx_executor_ws_upstream_named_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'bot-handler.mts')
	os.write_file(app_file, '
export function websocket_upstream(frame) {
  const payload = frame.payloadJson({ text: "fallback" });
  return {
    handled: true,
    commands: [
      {
        type: "provider.message.send",
        provider: frame.provider,
        instance: frame.instance,
        target: frame.target,
        target_type: frame.targetType || "chat_id",
        message_type: "text",
        text: "echo " + payload.text,
        metadata: {
          event_type: frame.eventType,
          dispatch_kind: frame.runtime.dispatchKind
        }
      }
    ]
  };
}
') or {
		panic(err)
	}
	defer {
		os.rm(app_file) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    1
		app_entry:       app_file
		module_root:     temp_dir
		runtime_profile: 'node'
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	resp := executor.dispatch_websocket_upstream(mut app, transport.WorkerWebSocketUpstreamDispatchRequest{
		mode:        'websocket_upstream'
		event:       'message'
		id:          'upstream_req_001'
		provider:    'feishu'
		instance:    'main'
		trace_id:    'trace_upstream_001'
		event_type:  'im.message.receive_v1'
		message_id:  'om_test_001'
		target:      'chat_test_001'
		target_type: 'chat_id'
		payload:     '{"text":"ping"}'
		received_at: 1710000000
		metadata:    {
			'source': 'test'
		}
	}) or { panic(err) }
	assert resp.mode == 'websocket_upstream'
	assert resp.event == 'result'
	assert resp.id == 'upstream_req_001'
	assert resp.handled
	assert resp.commands.len == 1
	assert resp.commands[0].type_ == 'provider.message.send'
	assert resp.commands[0].provider == 'feishu'
	assert resp.commands[0].instance == 'main'
	assert resp.commands[0].target == 'chat_test_001'
	assert resp.commands[0].target_type == 'chat_id'
	assert resp.commands[0].message_type == 'text'
	assert resp.commands[0].text == 'echo ping'
	assert resp.commands[0].metadata['event_type'] == 'im.message.receive_v1'
	assert resp.commands[0].metadata['dispatch_kind'] == 'websocket_upstream'
}

fn test_inproc_vjsx_executor_dispatch_websocket_upstream_supports_response_payload() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_vjsx_executor_ws_upstream_response_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'bot-handler.mts')
	os.write_file(app_file, '
export function websocket_upstream(frame) {
  return {
    handled: true,
    commands: [],
    response: {
      status: 202,
      headers: {
        "content-type": "application/json"
      },
      body: JSON.stringify({ ok: true, eventType: frame.eventType })
    }
  };
}
') or {
		panic(err)
	}
	defer {
		os.rm(app_file) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    1
		app_entry:       app_file
		module_root:     temp_dir
		runtime_profile: 'node'
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	resp := executor.dispatch_websocket_upstream(mut app, transport.WorkerWebSocketUpstreamDispatchRequest{
		mode:        'websocket_upstream'
		event:       'action'
		id:          'upstream_req_response_001'
		provider:    'feishu'
		instance:    'main'
		trace_id:    'trace_upstream_response_001'
		event_type:  'card.action.trigger'
		message_id:  'om_test_response_001'
		target:      'chat_test_response_001'
		target_type: 'chat_id'
		payload:     '{"text":"ping"}'
		received_at: 1710000000
	}) or { panic(err) }
	assert resp.handled
	assert resp.commands.len == 0
	assert resp.status == 202
	assert resp.headers['content-type'] == 'application/json'
	assert resp.body.contains('"eventType":"card.action.trigger"')
}

fn test_inproc_vjsx_executor_dispatch_websocket_upstream_exposes_runtime_read_text_file() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_vjsx_executor_ws_upstream_fs_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'bot-handler.mts')
	data_file := os.join_path(temp_dir, 'payload.txt')
	os.write_file(data_file, 'hello from runtime.readTextFile') or { panic(err) }
	os.write_file(app_file,
		'
export function websocket_upstream(frame) {
  return {
    handled: true,
    commands: [
      {
        type: "provider.message.send",
        provider: frame.provider,
        instance: frame.instance,
        target: frame.target,
        target_type: frame.targetType || "chat_id",
        message_type: "text",
        text: frame.runtime.readTextFile("' +
		data_file.replace('\\', '\\\\').replace('"', '\\"') + '", "fallback")
      }
    ]
  };
}
') or {
		panic(err)
	}
	defer {
		os.rm(app_file) or {}
		os.rm(data_file) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    1
		app_entry:       app_file
		module_root:     temp_dir
		runtime_profile: 'node'
		enable_fs:       true
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	resp := executor.dispatch_websocket_upstream(mut app, transport.WorkerWebSocketUpstreamDispatchRequest{
		mode:        'websocket_upstream'
		event:       'message'
		id:          'upstream_fs_req_001'
		provider:    'feishu'
		instance:    'main'
		trace_id:    'trace_upstream_fs_001'
		event_type:  'im.message.receive_v1'
		message_id:  'om_test_fs_001'
		target:      'chat_test_fs_001'
		target_type: 'chat_id'
		payload:     '{"text":"ping"}'
		received_at: 1710000000
	}) or { panic(err) }
	assert resp.handled
	assert resp.commands.len == 1
	assert resp.commands[0].text == 'hello from runtime.readTextFile'
}

fn test_inproc_vjsx_executor_dispatch_websocket_upstream_can_parse_codex_session_jsonl() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_vjsx_executor_ws_upstream_session_parse_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'bot-handler.mts')
	session_file := os.join_path(temp_dir, 'session.jsonl')
	os.write_file(session_file,
		'{"timestamp":"2026-03-27T14:00:02.896Z","type":"event_msg","payload":{"type":"agent_message","message":"final answer from parser test","phase":"final_answer"}}\n') or {
		panic(err)
	}
	os.write_file(app_file,
		'
function readFinalAnswerFromSessionPath(runtime, sessionPath) {
  const raw = runtime.readTextFile(sessionPath, "");
  if (typeof raw !== "string" || raw.trim() === "") {
    return "";
  }
  const lines = raw.split(/\\r?\\n/).filter(Boolean);
  for (let i = lines.length - 1; i >= 0; i -= 1) {
    let row;
    try {
      row = JSON.parse(lines[i]);
    } catch (_) {
      continue;
    }
    const payload = row && typeof row === "object" ? row.payload : undefined;
    if (!payload || typeof payload !== "object") {
      continue;
    }
    if (row.type === "event_msg" && payload.type === "agent_message" && typeof payload.message === "string" && payload.message.trim() !== "") {
      return payload.message.trim();
    }
  }
  return "";
}

export function websocket_upstream(frame) {
  return {
    handled: true,
    commands: [
      {
        type: "provider.message.send",
        provider: frame.provider,
        instance: frame.instance,
        target: frame.target,
        target_type: frame.targetType || "chat_id",
        message_type: "text",
        text: readFinalAnswerFromSessionPath(frame.runtime, "' +
		session_file.replace('\\', '\\\\').replace('"', '\\"') + '")
      }
    ]
  };
}
') or {
		panic(err)
	}
	defer {
		os.rm(app_file) or {}
		os.rm(session_file) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    1
		app_entry:       app_file
		module_root:     temp_dir
		runtime_profile: 'node'
		enable_fs:       true
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	resp := executor.dispatch_websocket_upstream(mut app, transport.WorkerWebSocketUpstreamDispatchRequest{
		mode:        'websocket_upstream'
		event:       'message'
		id:          'upstream_session_parse_req_001'
		provider:    'feishu'
		instance:    'main'
		trace_id:    'trace_upstream_session_parse_001'
		event_type:  'im.message.receive_v1'
		message_id:  'om_test_session_parse_001'
		target:      'chat_test_session_parse_001'
		target_type: 'chat_id'
		payload:     '{"text":"ping"}'
		received_at: 1710000000
	}) or { panic(err) }
	assert resp.handled
	assert resp.commands.len == 1
	assert resp.commands[0].text == 'final answer from parser test'
}

fn test_inproc_vjsx_executor_dispatch_websocket_upstream_read_text_file_survives_await() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_vjsx_executor_ws_upstream_fs_await_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'bot-handler.mts')
	data_file := os.join_path(temp_dir, 'payload.txt')
	os.write_file(data_file, 'hello after await') or { panic(err) }
	os.write_file(app_file,
		'
export async function websocket_upstream(frame) {
  await Promise.resolve();
  return {
    handled: true,
    commands: [
      {
        type: "provider.message.send",
        provider: frame.provider,
        instance: frame.instance,
        target: frame.target,
        target_type: frame.targetType || "chat_id",
        message_type: "text",
        text: frame.runtime.readTextFile("' +
		data_file.replace('\\', '\\\\').replace('"', '\\"') + '", "fallback")
      }
    ]
  };
}
') or {
		panic(err)
	}
	defer {
		os.rm(app_file) or {}
		os.rm(data_file) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    1
		app_entry:       app_file
		module_root:     temp_dir
		runtime_profile: 'node'
		enable_fs:       true
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	resp := executor.dispatch_websocket_upstream(mut app, transport.WorkerWebSocketUpstreamDispatchRequest{
		mode:        'websocket_upstream'
		event:       'message'
		id:          'upstream_fs_await_req_001'
		provider:    'feishu'
		instance:    'main'
		trace_id:    'trace_upstream_fs_await_001'
		event_type:  'im.message.receive_v1'
		message_id:  'om_test_fs_await_001'
		target:      'chat_test_fs_await_001'
		target_type: 'chat_id'
		payload:     '{"text":"ping"}'
		received_at: 1710000000
	}) or { panic(err) }
	assert resp.handled
	assert resp.commands.len == 1
	assert resp.commands[0].text == 'hello after await'
}

fn test_inproc_vjsx_executor_dispatch_websocket_upstream_read_text_file_survives_import_helper() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_vjsx_executor_ws_upstream_fs_import_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'app.mts')
	helper_file := os.join_path(temp_dir, 'helper.mjs')
	data_file := os.join_path(temp_dir, 'payload.txt')
	os.write_file(data_file, 'hello from import helper') or { panic(err) }
	os.write_file(helper_file, '
export function readViaHelper(runtime, path) {
  return runtime.readTextFile(path, "fallback");
}
') or {
		panic(err)
	}
	os.write_file(app_file,
		'
import { readViaHelper } from "./helper.mjs";

export function websocket_upstream(frame) {
  return {
    handled: true,
    commands: [
      {
        type: "provider.message.send",
        provider: frame.provider,
        instance: frame.instance,
        target: frame.target,
        target_type: frame.targetType || "chat_id",
        message_type: "text",
        text: readViaHelper(frame.runtime, "' +
		data_file.replace('\\', '\\\\').replace('"', '\\"') + '")
      }
    ]
  };
}
') or {
		panic(err)
	}
	defer {
		os.rm(app_file) or {}
		os.rm(helper_file) or {}
		os.rm(data_file) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    1
		app_entry:       app_file
		module_root:     temp_dir
		runtime_profile: 'node'
		enable_fs:       true
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	resp := executor.dispatch_websocket_upstream(mut app, transport.WorkerWebSocketUpstreamDispatchRequest{
		mode:        'websocket_upstream'
		event:       'message'
		id:          'upstream_fs_import_req_001'
		provider:    'feishu'
		instance:    'main'
		trace_id:    'trace_upstream_fs_import_001'
		event_type:  'im.message.receive_v1'
		message_id:  'om_test_fs_import_001'
		target:      'chat_test_fs_import_001'
		target_type: 'chat_id'
		payload:     '{"text":"ping"}'
		received_at: 1710000000
	}) or { panic(err) }
	assert resp.handled
	assert resp.commands.len == 1
	assert resp.commands[0].text == 'hello from import helper'
}

fn test_inproc_vjsx_executor_dispatch_websocket_upstream_read_text_file_after_sqlite_await() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_vjsx_executor_ws_upstream_fs_sqlite_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'app.mts')
	data_file := os.join_path(temp_dir, 'payload.txt')
	db_file := os.join_path(temp_dir, 'state.sqlite')
	os.write_file(data_file, 'hello after sqlite await') or { panic(err) }
	os.write_file(app_file,
		'
import { open } from "sqlite";

let dbPromise;

async function db(path) {
  if (!dbPromise) {
    dbPromise = open({ path }).then(async (database) => {
      await database.exec("create table if not exists test_state (id integer primary key, value text not null)");
      return database;
    });
  }
  return dbPromise;
}

export async function websocket_upstream(frame) {
  const database = await db("' +
		db_file.replace('\\', '\\\\').replace('"', '\\"') +
		'");
  await database.exec("insert into test_state (value) values (?)", ["ok"]);
  return {
    handled: true,
    commands: [
      {
        type: "provider.message.send",
        provider: frame.provider,
        instance: frame.instance,
        target: frame.target,
        target_type: frame.targetType || "chat_id",
        message_type: "text",
        text: frame.runtime.readTextFile("' + data_file.replace('\\', '\\\\').replace('"', '\\"') +
		'", "fallback")
      }
    ]
  };
}
') or { panic(err) }
	defer {
		os.rm(app_file) or {}
		os.rm(data_file) or {}
		os.rm(db_file) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    1
		app_entry:       app_file
		module_root:     temp_dir
		runtime_profile: 'node'
		enable_fs:       true
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	resp := executor.dispatch_websocket_upstream(mut app, transport.WorkerWebSocketUpstreamDispatchRequest{
		mode:        'websocket_upstream'
		event:       'message'
		id:          'upstream_fs_sqlite_req_001'
		provider:    'feishu'
		instance:    'main'
		trace_id:    'trace_upstream_fs_sqlite_001'
		event_type:  'im.message.receive_v1'
		message_id:  'om_test_fs_sqlite_001'
		target:      'chat_test_fs_sqlite_001'
		target_type: 'chat_id'
		payload:     '{"text":"ping"}'
		received_at: 1710000000
	}) or { panic(err) }
	assert resp.handled
	assert resp.commands.len == 1
	assert resp.commands[0].text == 'hello after sqlite await'
}

fn test_inproc_vjsx_executor_dispatch_websocket_upstream_returns_unhandled_when_missing_handler() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_vjsx_executor_ws_upstream_missing_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'http-only-handler.mts')
	os.write_file(app_file,
		'export default function handle(ctx) { return ctx.ok({ ok: true, path: ctx.path }); }') or {
		panic(err)
	}
	defer {
		os.rm(app_file) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    1
		app_entry:       app_file
		module_root:     temp_dir
		runtime_profile: 'node'
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	resp := executor.dispatch_websocket_upstream(mut app, transport.WorkerWebSocketUpstreamDispatchRequest{
		mode:       'websocket_upstream'
		event:      'message'
		id:         'upstream_req_002'
		provider:   'feishu'
		instance:   'main'
		trace_id:   'trace_upstream_002'
		event_type: 'im.message.receive_v1'
		target:     'chat_test_002'
	}) or { panic(err) }
	assert resp.mode == 'websocket_upstream'
	assert resp.event == 'result'
	assert resp.id == 'upstream_req_002'
	assert !resp.handled
	assert resp.commands.len == 0
}

fn test_inproc_vjsx_executor_supports_default_object_bot_entry_shape() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_vjsx_executor_bot_entry_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'bot-entry.mts')
	os.write_file(app_file, '
const bot = {
  prefix: "bot",
  http(ctx) {
    return ctx.json({ ok: true, prefix: this.prefix, dispatchKind: ctx.runtime.dispatchKind }, 209);
  },
  websocket_upstream(frame) {
    const payload = frame.payloadJson({ text: "fallback" });
    return [
      {
        type: "provider.message.send",
        provider: frame.provider,
        instance: frame.instance,
        target: frame.target,
        target_type: frame.targetType || "chat_id",
        message_type: "text",
        text: this.prefix + ":" + payload.text,
        metadata: {
          lane_id: frame.runtime.laneId,
          event: frame.event
        }
      }
    ];
  }
};

export const http = () => ({ status: 500, body: "unexpected named handler" });
export default bot;
') or {
		panic(err)
	}
	defer {
		os.rm(app_file) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    1
		app_entry:       app_file
		module_root:     temp_dir
		runtime_profile: 'node'
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	http_outcome := executor.dispatch_http(mut app, exec.HttpLogicDispatchRequest{
		method:      'GET'
		path:        '/bot'
		req:         http.Request{
			method: .get
			url:    '/bot'
			host:   'example.test'
		}
		remote_addr: '127.0.0.1'
		trace_id:    'trace_bot_http'
		request_id:  'req_bot_http'
	}) or { panic(err) }
	assert http_outcome.response.status == 209
	assert http_outcome.response.body.contains('"prefix":"bot"')
	assert http_outcome.response.body.contains('"dispatchKind":"http"')

	upstream_resp := executor.dispatch_websocket_upstream(mut app, transport.WorkerWebSocketUpstreamDispatchRequest{
		mode:        'websocket_upstream'
		event:       'message'
		id:          'upstream_req_003'
		provider:    'feishu'
		instance:    'main'
		trace_id:    'trace_upstream_003'
		event_type:  'im.message.receive_v1'
		message_id:  'om_test_003'
		target:      'chat_test_003'
		target_type: 'chat_id'
		payload:     '{"text":"hello"}'
		received_at: 1710000001
	}) or { panic(err) }
	assert upstream_resp.handled
	assert upstream_resp.commands.len == 1
	assert upstream_resp.commands[0].text == 'bot:hello'
	assert upstream_resp.commands[0].metadata['event'] == 'message'
	assert upstream_resp.commands[0].metadata['lane_id'] != ''
}

fn test_inproc_vjsx_executor_runs_startup_and_app_startup_hooks() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_vjsx_executor_startup_hooks_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'startup-hooks.mts')
	os.write_file(app_file, '
let laneStartupCount = 0;
let appStartupCount = 0;

const app = {
  async startup(runtime) {
    laneStartupCount += 1;
    return [];
  },
  async app_startup(runtime) {
    appStartupCount += 1;
    return [];
  },
  http(ctx) {
    return ctx.json({
      laneId: ctx.runtime.laneId,
      laneStartupCount,
      appStartupCount
    }, 200);
  }
};

export default app;
') or {
		panic(err)
	}
	defer {
		os.rm(app_file) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    2
		app_entry:       app_file
		module_root:     temp_dir
		runtime_profile: 'node'
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	first := executor.dispatch_http(mut app, exec.HttpLogicDispatchRequest{
		method:      'GET'
		path:        '/startup'
		req:         http.Request{
			method: .get
			url:    '/startup'
			host:   'example.test'
		}
		remote_addr: '127.0.0.1'
		trace_id:    'trace_startup_1'
		request_id:  'req_startup_1'
	}) or { panic(err) }
	second := executor.dispatch_http(mut app, exec.HttpLogicDispatchRequest{
		method:      'GET'
		path:        '/startup'
		req:         http.Request{
			method: .get
			url:    '/startup'
			host:   'example.test'
		}
		remote_addr: '127.0.0.1'
		trace_id:    'trace_startup_2'
		request_id:  'req_startup_2'
	}) or { panic(err) }
	assert first.response.status == 200
	assert second.response.status == 200
	assert first.response.body.contains('"laneStartupCount":1')
	assert second.response.body.contains('"laneStartupCount":1')
	assert first.response.body.contains('"appStartupCount":1')
	assert second.response.body.contains('"appStartupCount":0')
}

fn test_inproc_vjsx_executor_executes_app_startup_commands_once() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_vjsx_executor_app_startup_commands_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'app-startup-commands.mts')
	os.write_file(app_file, '
let appStartupCount = 0;

const app = {
  async app_startup(runtime) {
    appStartupCount += 1;
    const command = {};
    command.type = "provider.instance.upsert";
    command.provider = "demo";
    command.instance = "main";
    command.content = "{\\"value\\":\\"startup_value\\"}";
    command.metadata = { desired_state: "connected" };
    return { commands: [command] };
  },
  http(ctx) {
    return ctx.json({ appStartupCount }, 200);
  }
};

export default app;
') or {
		panic(err)
	}
	defer {
		os.rm(app_file) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    1
		app_entry:       app_file
		module_root:     temp_dir
		runtime_profile: 'node'
	})
	defer {
		executor.close()
	}
	mut app := App{
		providers: ProviderRuntimeHub{
			feishu: feishu.FeishuState{
				apps:    map[string]cfg_mod.FeishuAppConfig{}
				runtime: map[string]feishu.ProviderRuntime{}
			}
		}
	}
	mut facade := app.as_facade()
	resp := executor.dispatch_http(mut facade, exec.HttpLogicDispatchRequest{
		method:      'GET'
		path:        '/startup-command'
		req:         http.Request{
			method: .get
			url:    '/startup-command'
			host:   'example.test'
		}
		remote_addr: '127.0.0.1'
		trace_id:    'trace_startup_command'
		request_id:  'req_startup_command'
	}) or { panic(err) }
	assert resp.response.status == 200
	assert resp.response.body.contains('"appStartupCount":1')
	spec := app.provider_instance_get('demo', 'main') or { panic('missing provider instance spec') }
	assert spec.provider == 'demo'
	assert spec.instance == 'main'
	assert spec.config_json.contains('"value":"startup_value"')
}

fn test_inproc_vjsx_executor_dispatch_websocket_event_runs_script_handler() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_vjsx_executor_websocket_script_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'websocket-handler.js')
	os.write_file(app_file,
		'globalThis.__vhttpd_websocket_handle = (frame) => [{ event: "set_meta", key: "relay_server_id", value: frame.query.serverId || "" }, { event: "join", room: "relay:session:" + (frame.query.serverId || "") }, { event: "send", targetId: frame.id, data: JSON.stringify({ ok: true, event: frame.event }), opcode: "text" }];') or {
		panic(err)
	}
	defer {
		os.rm(app_file) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    1
		app_entry:       app_file
		module_root:     temp_dir
		runtime_profile: 'script'
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	resp := executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'open'
		id:          'ws_conn_script'
		path:        '/ws'
		query:       {
			'serverId': 'srv_demo'
		}
		headers:     {
			'host': 'relay.test'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_script'
		trace_id:    'trace_ws_script'
		rooms:       []string{}
		metadata:    map[string]string{}
	}) or { panic(err) }
	assert resp.mode == 'websocket_dispatch'
	assert resp.accepted
	assert !resp.closed
	assert resp.commands.len == 3
	assert resp.commands[0].event == 'set_meta'
	assert resp.commands[0].id == 'ws_conn_script'
	assert resp.commands[0].key == 'relay_server_id'
	assert resp.commands[0].value == 'srv_demo'
	assert resp.commands[1].event == 'join'
	assert resp.commands[1].room == 'relay:session:srv_demo'
	assert resp.commands[2].event == 'send'
	assert resp.commands[2].target_id == 'ws_conn_script'
	assert resp.commands[2].data.contains('"ok":true')
	assert executor.lane_snapshot()[0].served_requests == 1
}

fn test_inproc_vjsx_executor_dispatch_websocket_event_runs_module_handler() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_vjsx_executor_websocket_module_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'websocket-handler.mts')
	os.write_file(app_file, '
const app = {
  websocket(frame) {
    return {
      accepted: true,
      closed: frame.event === "close",
      errorClass: "relay_state",
      commands: [
        { event: "close", code: 1011, reason: "relay_reset" }
      ]
    };
  }
};

export default app;
') or {
		panic(err)
	}
	defer {
		os.rm(app_file) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    1
		app_entry:       app_file
		module_root:     temp_dir
		runtime_profile: 'node'
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	resp := executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'close'
		id:          'ws_conn_module'
		path:        '/ws'
		query:       map[string]string{}
		headers:     {
			'host': 'relay.test'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_module'
		trace_id:    'trace_ws_module'
		code:        1001
		reason:      'client_closed'
		rooms:       []string{}
		metadata:    map[string]string{}
	}) or { panic(err) }
	assert resp.accepted
	assert resp.closed
	assert resp.error_class == 'relay_state'
	assert resp.commands.len == 1
	assert resp.commands[0].event == 'close'
	assert resp.commands[0].id == 'ws_conn_module'
	assert resp.commands[0].code == 1011
	assert resp.commands[0].reason == 'relay_reset'
}

fn test_inproc_vjsx_executor_dispatch_websocket_event_exposes_binary_helpers() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_vjsx_executor_websocket_binary_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'websocket-binary-handler.mts')
	os.write_file(app_file, '
const app = {
  websocket(frame) {
    return {
      accepted: true,
      commands: [
        {
          event: "send",
          targetId: frame.id,
          opcode: frame.opcode,
          data: frame.opcode === "binary" ? frame.dataBase64("") : frame.dataText("")
        }
      ]
    };
  }
};

export default app;
') or {
		panic(err)
	}
	defer {
		os.rm(app_file) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    1
		app_entry:       app_file
		module_root:     temp_dir
		runtime_profile: 'node'
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	encoded := base64.encode([u8(1), 2, 3, 4])
	resp := executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'message'
		id:          'ws_conn_binary'
		path:        '/ws'
		query:       map[string]string{}
		headers:     {
			'host': 'relay.test'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_binary'
		trace_id:    'trace_ws_binary'
		opcode:      'binary'
		data:        encoded
		rooms:       []string{}
		metadata:    map[string]string{}
	}) or { panic(err) }
	assert resp.accepted
	assert resp.commands.len == 1
	assert resp.commands[0].event == 'send'
	assert resp.commands[0].opcode == 'binary'
	assert resp.commands[0].data == encoded
}

fn test_inproc_vjsx_executor_runtime_websocket_dispatch_supports_timer_commands() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_vjsx_executor_websocket_runtime_dispatch_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'websocket-runtime-dispatch.mts')
	os.write_file(app_file, '
const app = {
  websocket(frame) {
    if (frame.event === "open") {
      setTimeout(() => {
        frame.runtime.websocketDispatch([
          { event: "set_meta", id: frame.id, key: "timer_ready", value: "1" },
          { event: "join", id: frame.id, room: "timer:room" }
        ]);
      }, 20);
    }
    return { accepted: true, commands: [] };
  }
};

export default app;
') or {
		panic(err)
	}
	defer {
		os.rm(app_file) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    1
		app_entry:       app_file
		module_root:     temp_dir
		runtime_profile: 'node'
	})
	defer {
		executor.close()
	}
	mut app := App{
		websocket: WebSocketRuntime{
			state: ws.HubState{
				conns:        map[string]ws.HubConn{}
				room_members: map[string]map[string]bool{}
				conn_rooms:   map[string]map[string]bool{}
				conn_meta:    map[string]map[string]string{}
				pending:      map[string][]ws.HubPendingMessage{}
			}
		}
	}
	mut facade := app.as_facade()
	app.websocket.state.conns['ws_timer'] = ws.HubConn{
		id:         'ws_timer'
		request_id: 'req_ws_timer'
		trace_id:   'trace_ws_timer'
		path:       '/ws'
		lifecycle: &ws.DispatchConnState{phase: .open}
	}
	resp := executor.dispatch_websocket_event(mut facade, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'open'
		id:          'ws_timer'
		path:        '/ws'
		query:       map[string]string{}
		headers:     {
			'host': 'relay.test'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_timer'
		trace_id:    'trace_ws_timer'
		rooms:       []string{}
		metadata:    map[string]string{}
	}) or { panic(err) }
	assert resp.accepted
	time.sleep(80 * time.millisecond)
	executor.pump_all_lane_sessions() or { panic(err) }
	snapshot := app.websocket.snapshot(true, 10, 0, '', 'ws_timer')
	assert snapshot.connections.len == 1
	assert snapshot.connections[0].metadata['timer_ready'] == '1'
	assert 'timer:room' in snapshot.connections[0].rooms
}

fn test_inproc_vjsx_executor_runtime_websocket_dispatch_auto_pumps_scheduled_timer() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_vjsx_executor_websocket_runtime_auto_pump_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'websocket-runtime-auto-pump.mts')
	os.write_file(app_file, '
const app = {
  websocket(frame) {
    if (frame.event === "open") {
      setTimeout(() => {
        frame.runtime.websocketDispatch([
          { event: "set_meta", id: frame.id, key: "timer_ready", value: "1" }
        ]);
      }, 20);
    }
    return { accepted: true, commands: [] };
  }
};

export default app;
') or {
		panic(err)
	}
	defer {
		os.rm(app_file) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    1
		app_entry:       app_file
		module_root:     temp_dir
		runtime_profile: 'node'
	})
	defer {
		executor.close()
	}
	mut app := App{
		websocket: WebSocketRuntime{
			state: ws.HubState{
				conns:        map[string]ws.HubConn{}
				room_members: map[string]map[string]bool{}
				conn_rooms:   map[string]map[string]bool{}
				conn_meta:    map[string]map[string]string{}
				pending:      map[string][]ws.HubPendingMessage{}
			}
		}
	}
	mut facade2 := app.as_facade()
	app.websocket.state.conns['ws_timer_pump'] = ws.HubConn{
		id:         'ws_timer_pump'
		request_id: 'req_ws_timer_pump'
		trace_id:   'trace_ws_timer_pump'
		path:       '/ws'
		lifecycle: &ws.DispatchConnState{phase: .open}
	}
	resp := executor.dispatch_websocket_event(mut facade2, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'open'
		id:          'ws_timer_pump'
		path:        '/ws'
		query:       map[string]string{}
		headers:     {
			'host': 'relay.test'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_timer_pump'
		trace_id:    'trace_ws_timer_pump'
		rooms:       []string{}
		metadata:    map[string]string{}
	}) or { panic(err) }
	assert resp.accepted
	// Observe the asynchronous wakeup instead of assuming the worker ran in 80ms.
	// Do not pump manually: the regression must still prove automatic delivery.
	deadline := time.now().add(2 * time.second)
	mut after_wakeup := app.websocket.snapshot(true, 10, 0, '', 'ws_timer_pump')
	for time.now() < deadline {
		if after_wakeup.connections.len == 1
			&& after_wakeup.connections[0].metadata['timer_ready'] == '1' { break }
		time.sleep(time.millisecond)
		after_wakeup = app.websocket.snapshot(true, 10, 0, '', 'ws_timer_pump')
	}
	assert after_wakeup.connections.len == 1
	assert after_wakeup.connections[0].metadata['timer_ready'] == '1'
}

fn test_inproc_vjsx_executor_runtime_websocket_dispatch_returns_failures() {
	temp_dir := os.join_path(os.temp_dir(),
		'vhttpd_vjsx_executor_websocket_runtime_dispatch_failure_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'websocket-runtime-dispatch-failure.mts')
	os.write_file(app_file, '
const app = {
  websocket(frame) {
    if (frame.event === "open") {
      setTimeout(() => {
        const result = frame.runtime.websocketDispatch([
          { event: "send", targetId: "missing_conn", data: "ping" }
        ], { ok: false, failures: [] });
        const failures = Array.isArray(result?.failures) ? result.failures.length : 0;
        frame.runtime.websocketDispatch([
          { event: "set_meta", id: frame.id, key: "dispatch_failure_count", value: String(failures) }
        ]);
      }, 20);
    }
    return { accepted: true, commands: [] };
  }
};

export default app;
') or {
		panic(err)
	}
	defer {
		os.rm(app_file) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    1
		app_entry:       app_file
		module_root:     temp_dir
		runtime_profile: 'node'
	})
	defer {
		executor.close()
	}
	mut app := App{
		websocket: WebSocketRuntime{
			state: ws.HubState{
				conns:        map[string]ws.HubConn{}
				room_members: map[string]map[string]bool{}
				conn_rooms:   map[string]map[string]bool{}
				conn_meta:    map[string]map[string]string{}
				pending:      map[string][]ws.HubPendingMessage{}
			}
		}
	}
	app.websocket.state.conns['ws_timer_failure'] = ws.HubConn{
		id:         'ws_timer_failure'
		request_id: 'req_ws_timer_failure'
		trace_id:   'trace_ws_timer_failure'
		path:       '/ws'
		lifecycle: &ws.DispatchConnState{phase: .open}
	}
	mut facade5 := app.as_facade()
	resp := executor.dispatch_websocket_event(mut facade5, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'open'
		id:          'ws_timer_failure'
		path:        '/ws'
		query:       map[string]string{}
		headers:     {
			'host': 'relay.test'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_timer_failure'
		trace_id:    'trace_ws_timer_failure'
		rooms:       []string{}
		metadata:    map[string]string{}
	}) or { panic(err) }
	assert resp.accepted
	time.sleep(80 * time.millisecond)
	executor.pump_all_lane_sessions() or { panic(err) }
	snapshot := app.websocket.snapshot(true, 10, 0, '', 'ws_timer_failure')
	assert snapshot.connections.len == 1
	assert snapshot.connections[0].metadata['dispatch_failure_count'] == '1'
	assert 'missing_conn' !in app.websocket.state.pending
}

fn test_inproc_vjsx_executor_runtime_timer_preserves_drain_when_target_changes() {
	temp_dir := os.join_path(os.temp_dir(),
		'vhttpd_vjsx_executor_drain_preserve_on_target_change_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'drain-preserve-on-target-change.mts')
	os.write_file(app_file, '
const storeName = "drain_guard";
const storeKey = "state";

function clone(value) {
  return JSON.parse(JSON.stringify(value));
}

const app = {
  websocket(frame) {
    if (frame.event === "open") {
      const store = frame.runtime.sessionStore(storeName);
      const state = {
        serverDataByConnection: { conn_demo: "new_target" },
        pendingDrainByConnection: {
          conn_demo: {
            token: "tok_demo",
            targetId: "old_target",
            frames: [{ data: "hello", opcode: "text" }]
          }
        }
      };
      store.set(storeKey, state);
      setTimeout(() => {
        const current = clone(store.get(storeKey, {}));
        const drain = current?.pendingDrainByConnection?.conn_demo;
        if (!drain) {
          return;
        }
        if (drain.token !== "tok_demo") {
          return;
        }
        if ((drain.targetId || "") !== "old_target") {
          return;
        }
        if (((current?.serverDataByConnection?.conn_demo) || "") !== "old_target") {
          return;
        }
        delete current.pendingDrainByConnection.conn_demo;
        store.set(storeKey, current);
      }, 20);
    }
    return { accepted: true, commands: [] };
  },
  http(ctx) {
    const store = ctx.runtime.sessionStore(storeName);
    return ctx.json(store.get(storeKey, {}), 200);
  }
};

export default app;
') or {
		panic(err)
	}
	defer {
		os.rm(app_file) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    1
		app_entry:       app_file
		module_root:     temp_dir
		runtime_profile: 'node'
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	resp := executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'open'
		id:          'ws_drain_guard_preserve'
		path:        '/ws'
		query:       map[string]string{}
		headers:     {
			'host': 'relay.test'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_drain_guard_preserve'
		trace_id:    'trace_ws_drain_guard_preserve'
		rooms:       []string{}
		metadata:    map[string]string{}
	}) or { panic(err) }
	assert resp.accepted
	time.sleep(80 * time.millisecond)
	executor.pump_all_lane_sessions() or { panic(err) }
	state := executor.dispatch_http(mut app, exec.HttpLogicDispatchRequest{
		method:      'GET'
		path:        '/state'
		req:         http.Request{
			method: .get
			url:    '/state'
			host:   'relay.test'
		}
		remote_addr: '127.0.0.1'
		trace_id:    'trace_drain_guard_preserve_state'
		request_id:  'req_drain_guard_preserve_state'
	}) or { panic(err) }
	assert state.response.status == 200
	assert state.response.body.contains('"conn_demo":{"token":"tok_demo"')
	assert state.response.body.contains('"serverDataByConnection":{"conn_demo":"new_target"}')
}

fn test_inproc_vjsx_executor_runtime_timer_finalizes_drain_when_target_still_matches() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_vjsx_executor_drain_finalize_match_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'drain-finalize-match.mts')
	os.write_file(app_file, '
const storeName = "drain_guard_match";
const storeKey = "state";

function clone(value) {
  return JSON.parse(JSON.stringify(value));
}

const app = {
  websocket(frame) {
    if (frame.event === "open") {
      const store = frame.runtime.sessionStore(storeName);
      const state = {
        serverDataByConnection: { conn_demo: "same_target" },
        pendingDrainByConnection: {
          conn_demo: {
            token: "tok_demo",
            targetId: "same_target",
            frames: [{ data: "hello", opcode: "text" }]
          }
        }
      };
      store.set(storeKey, state);
      setTimeout(() => {
        const current = clone(store.get(storeKey, {}));
        const drain = current?.pendingDrainByConnection?.conn_demo;
        if (!drain) {
          return;
        }
        if (drain.token !== "tok_demo") {
          return;
        }
        if ((drain.targetId || "") !== "same_target") {
          return;
        }
        if (((current?.serverDataByConnection?.conn_demo) || "") !== "same_target") {
          return;
        }
        delete current.pendingDrainByConnection.conn_demo;
        store.set(storeKey, current);
      }, 20);
    }
    return { accepted: true, commands: [] };
  },
  http(ctx) {
    const store = ctx.runtime.sessionStore(storeName);
    return ctx.json(store.get(storeKey, {}), 200);
  }
};

export default app;
') or {
		panic(err)
	}
	defer {
		os.rm(app_file) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    1
		app_entry:       app_file
		module_root:     temp_dir
		runtime_profile: 'node'
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	resp := executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'open'
		id:          'ws_drain_guard_finalize'
		path:        '/ws'
		query:       map[string]string{}
		headers:     {
			'host': 'relay.test'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_drain_guard_finalize'
		trace_id:    'trace_ws_drain_guard_finalize'
		rooms:       []string{}
		metadata:    map[string]string{}
	}) or { panic(err) }
	assert resp.accepted
	time.sleep(80 * time.millisecond)
	executor.pump_all_lane_sessions() or { panic(err) }
	state := executor.dispatch_http(mut app, exec.HttpLogicDispatchRequest{
		method:      'GET'
		path:        '/state'
		req:         http.Request{
			method: .get
			url:    '/state'
			host:   'relay.test'
		}
		remote_addr: '127.0.0.1'
		trace_id:    'trace_drain_guard_finalize_state'
		request_id:  'req_drain_guard_finalize_state'
	}) or { panic(err) }
	assert state.response.status == 200
	assert state.response.body.contains('"pendingDrainByConnection":{}')
	assert state.response.body.contains('"serverDataByConnection":{"conn_demo":"same_target"}')
}

fn test_inproc_vjsx_executor_websocket_dispatch_main_chain_keeps_failures_out_of_info_followups() {
	temp_dir := os.join_path(os.temp_dir(),
		'vhttpd_vjsx_executor_websocket_dispatch_main_failure_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	app_file := os.join_path(temp_dir, 'websocket-dispatch-main-failure.mts')
	os.write_file(app_file, '
const app = {
  websocket(frame) {
    if (frame.event === "message") {
      return {
        accepted: true,
        commands: [
          { event: "send", targetId: "missing_conn", data: "ping" }
        ]
      };
    }
    return { accepted: true, commands: [] };
  }
};

export default app;
') or {
		panic(err)
	}
	defer {
		os.rm(app_file) or {}
	}
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:    1
		app_entry:       app_file
		module_root:     temp_dir
		runtime_profile: 'node'
	})
	defer {
		executor.close()
	}
	mut app := App{
		websocket: WebSocketRuntime{
			state: ws.HubState{
				conns:        map[string]ws.HubConn{}
				room_members: map[string]map[string]bool{}
				conn_rooms:   map[string]map[string]bool{}
				conn_meta:    map[string]map[string]string{}
				pending:      map[string][]ws.HubPendingMessage{}
			}
		}
	}
	app.websocket.state.conns['ws_main_failure'] = ws.HubConn{
		id:         'ws_main_failure'
		request_id: 'req_ws_main_failure'
		trace_id:   'trace_ws_main_failure'
		path:       '/ws'
		lifecycle: &ws.DispatchConnState{phase: .open}
	}
	mut facade6 := app.as_facade()
	open_resp := executor.dispatch_websocket_event(mut facade6, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'open'
		id:          'ws_main_failure'
		path:        '/ws'
		query:       map[string]string{}
		headers:     {
			'host': 'relay.test'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_main_failure'
		trace_id:    'trace_ws_main_failure'
		rooms:       []string{}
		metadata:    map[string]string{}
	}) or { panic(err) }
	assert open_resp.accepted
	room_members, member_metadata, room_counts, presence_users :=
		app.websocket.state.presence_snapshot('ws_main_failure')
	msg_resp := executor.dispatch_websocket_event(mut facade6, transport.WorkerWebSocketFrame{
		mode:            'websocket_dispatch'
		event:           'message'
		id:              'ws_main_failure'
		path:            '/ws'
		query:           map[string]string{}
		headers:         {
			'host': 'relay.test'
		}
		remote_addr:     '127.0.0.1'
		request_id:      'req_ws_main_failure'
		trace_id:        'trace_ws_main_failure'
		opcode:          'text'
		data:            'hello'
		rooms:           app.websocket.state.rooms_snapshot('ws_main_failure')
		metadata:        app.websocket.state.meta_snapshot('ws_main_failure')
		room_members:    room_members
		member_metadata: member_metadata
		room_counts:     room_counts
		presence_users:  presence_users
	}) or { panic(err) }
	assert msg_resp.accepted
	result := app.execute_websocket_dispatch_commands_result(msg_resp.commands)
	assert !result.has_close
	// Missing targets are rejected instead of retaining messages for retired connections.
	assert result.failures.len == 1
	assert result.failures[0].error_class == 'websocket_send_failed'
	assert 'missing_conn' !in app.websocket.state.pending
	if result.failures.len > 0 {
		websocket_dispatch_followup_failures('ws_main_failure', 'GET', '/ws', map[string]string{}, {
			'host': 'relay.test'
		}, '127.0.0.1', 'req_ws_main_failure', 'trace_ws_main_failure', result.failures) or {}
	}
	snapshot := app.websocket.snapshot(true, 10, 0, '', 'ws_main_failure')
	assert snapshot.connections.len == 1
	assert snapshot.connections[0].metadata['main_dispatch_failure_count'] == ''
}

fn paseo_test_variables() app_variables.Store {
	config := os.join_path(os.temp_dir(), 'vhttpd-paseo-fixture-${os.getpid()}', 'vhttpd.toml')
	store := app_variables.for_application(config, app_bundle.ApplicationIdentity{
		app_id: '890ab68c-2426-469a-9c9f-0eada037b94f'
	}) or { panic(err) }
	store.apply(app_variables.Change{
		action: 'set'
		name:   'PASEO_RELAY_PASSWORD'
		value:  'paseo-test-secret'
		secret: true
	}) or { panic(err) }
	return store
}

fn test_inproc_vjsx_executor_repo_paseo_relay_skeleton_boots() {
	// HTTP initializes this lane on the caller; WebSocket then reuses it on
	// its worker thread. Keep both to cover QuickJS stack-anchor handoff.
	app_file := os.join_path(os.dir(@FILE), '..', 'examples', 'paseo-relay', 'app.mts')
	assert os.exists(app_file)
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		variables:       paseo_test_variables()
		thread_count:    1
		app_entry:       app_file
		module_root:     os.dir(app_file)
		runtime_profile: 'node'
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	health := executor.dispatch_http(mut app, exec.HttpLogicDispatchRequest{
		method:      'GET'
		path:        '/healthz'
		req:         http.Request{
			method: .get
			url:    '/healthz'
			host:   'relay.test'
		}
		remote_addr: '127.0.0.1'
		trace_id:    'trace_paseo_health'
		request_id:  'req_paseo_health'
	}) or { panic(err) }
	assert health.response.status == 200
	assert health.response.body.contains('"app":"paseo-relay"')
	health_alias := executor.dispatch_http(mut app, exec.HttpLogicDispatchRequest{
		method:      'GET'
		path:        '/health'
		req:         http.Request{
			method: .get
			url:    '/health'
			host:   'relay.test'
		}
		remote_addr: '127.0.0.1'
		trace_id:    'trace_paseo_health_alias'
		request_id:  'req_paseo_health_alias'
	}) or { panic(err) }
	assert health_alias.response.status == 200
	assert health_alias.response.body.contains('"app":"paseo-relay"')
	control_open := executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'open'
		id:          'ws_control'
		path:        '/ws'
		query:       {
			'serverId': 'srv_repo_demo'
			'role':     'server'
			'v':        '2'
		}
		headers:     {
			'host':          'relay.test'
			'authorization': 'Bearer paseo-test-secret'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_control'
		trace_id:    'trace_ws_control'
		rooms:       []string{}
		metadata:    map[string]string{}
	}) or { panic(err) }
	assert control_open.accepted
	assert control_open.commands.any(it.event == 'set_meta' && it.key == 'relay_role'
		&& it.value == 'server-control')
	assert control_open.commands.any(it.event == 'send' && it.target_id == 'ws_control'
		&& it.data.contains('"type":"sync"'))
	client_open := executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'open'
		id:          'ws_client'
		path:        '/ws'
		query:       {
			'serverId': 'srv_repo_demo'
			'role':     'client'
			'v':        '2'
		}
		headers:     {
			'host':          'relay.test'
			'authorization': 'Bearer paseo-test-secret'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_client'
		trace_id:    'trace_ws_client'
		rooms:       []string{}
		metadata:    map[string]string{}
	}) or { panic(err) }
	assert client_open.accepted
	assert client_open.commands.any(it.event == 'set_meta' && it.key == 'relay_role'
		&& it.value == 'client')
	assert client_open.commands.any(it.event == 'set_meta' && it.key == 'relay_connection_id'
		&& it.value.starts_with('conn_'))
	assert client_open.commands.any(it.event == 'send' && it.target_id == 'ws_control'
		&& it.data.contains('"type":"connected"'))
}

fn test_inproc_vjsx_executor_repo_paseo_relay_isolates_versions_by_server_id() {
	app_file := os.join_path(os.dir(@FILE), '..', 'examples', 'paseo-relay', 'app.mts')
	assert os.exists(app_file)
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		variables:       paseo_test_variables()
		thread_count:    1
		app_entry:       app_file
		module_root:     os.dir(app_file)
		runtime_profile: 'node'
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	server_id := 'srv_version_isolation'
	legacy_open := executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'open'
		id:          'ws_legacy_server'
		path:        '/ws'
		query:       {
			'serverId': server_id
			'role':     'server'
			'v':        '1'
		}
		headers:     {
			'host':          'relay.test'
			'authorization': 'Bearer paseo-test-secret'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_legacy_server'
		trace_id:    'trace_ws_legacy_server'
		rooms:       []string{}
		metadata:    map[string]string{}
	}) or { panic(err) }
	assert legacy_open.accepted
	control_open := executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'open'
		id:          'ws_v2_control'
		path:        '/ws'
		query:       {
			'serverId': server_id
			'role':     'server'
			'v':        '2'
		}
		headers:     {
			'host':          'relay.test'
			'authorization': 'Bearer paseo-test-secret'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_v2_control'
		trace_id:    'trace_ws_v2_control'
		rooms:       []string{}
		metadata:    map[string]string{}
	}) or { panic(err) }
	assert control_open.accepted
	assert !control_open.commands.any(it.event == 'close' && it.target_id == 'ws_legacy_server')
	state := executor.dispatch_http(mut app, exec.HttpLogicDispatchRequest{
		method:      'GET'
		path:        '/state'
		req:         http.Request{
			method: .get
			url:    '/state'
			host:   'relay.test'
			header: http.new_header_from_map({.authorization: 'Bearer paseo-test-secret'})
		}
		remote_addr: '127.0.0.1'
		trace_id:    'trace_version_isolation_state'
		request_id:  'req_version_isolation_state'
	}) or { panic(err) }
	assert state.response.status == 200
	assert state.response.body.contains('"sessionCount":2')
	assert state.response.body.contains('"sessionKey":"relay-v1:${server_id}"')
	assert state.response.body.contains('"sessionKey":"relay-v2:${server_id}"')
}

fn test_inproc_vjsx_executor_repo_paseo_relay_buffers_and_flushes_client_frames() {
	app_file := os.join_path(os.dir(@FILE), '..', 'examples', 'paseo-relay', 'app.mts')
	assert os.exists(app_file)
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		variables:       paseo_test_variables()
		thread_count:    1
		app_entry:       app_file
		module_root:     os.dir(app_file)
		runtime_profile: 'node'
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	server_id := 'srv_buffer_demo'
	connection_id := 'conn_buffer_demo'
	control_open := executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'open'
		id:          'ws_control_buffer'
		path:        '/ws'
		query:       {
			'serverId': server_id
			'role':     'server'
			'v':        '2'
		}
		headers:     {
			'host':          'relay.test'
			'authorization': 'Bearer paseo-test-secret'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_control_buffer'
		trace_id:    'trace_ws_control_buffer'
		rooms:       []string{}
		metadata:    map[string]string{}
	}) or { panic(err) }
	assert control_open.accepted
	client_open := executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'open'
		id:          'ws_client_buffer'
		path:        '/ws'
		query:       {
			'serverId':     server_id
			'role':         'client'
			'v':            '2'
			'connectionId': connection_id
		}
		headers:     {
			'host':          'relay.test'
			'authorization': 'Bearer paseo-test-secret'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_client_buffer'
		trace_id:    'trace_ws_client_buffer'
		rooms:       []string{}
		metadata:    map[string]string{}
	}) or { panic(err) }
	assert client_open.accepted
	client_message := executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'message'
		id:          'ws_client_buffer'
		path:        '/ws'
		query:       {
			'serverId':     server_id
			'role':         'client'
			'v':            '2'
			'connectionId': connection_id
		}
		headers:     {
			'host': 'relay.test'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_client_buffer'
		trace_id:    'trace_ws_client_buffer'
		opcode:      'text'
		data:        '{"type":"hello"}'
		rooms:       ['relay:session:${server_id}', 'relay:conn:${server_id}:${connection_id}']
		metadata:    {
			'relay_server_id':     server_id
			'relay_version':       '2'
			'relay_role':          'client'
			'relay_connection_id': connection_id
		}
	}) or { panic(err) }
	assert client_message.accepted
	assert client_message.commands.len == 0
	state_before := executor.dispatch_http(mut app, exec.HttpLogicDispatchRequest{
		method:      'GET'
		path:        '/state'
		req:         http.Request{
			method: .get
			url:    '/state'
			host:   'relay.test'
			header: http.new_header_from_map({.authorization: 'Bearer paseo-test-secret'})
		}
		remote_addr: '127.0.0.1'
		trace_id:    'trace_state_before_flush'
		request_id:  'req_state_before_flush'
	}) or { panic(err) }
	assert state_before.response.body.contains('"pendingCount":1')
	server_data_open := executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'open'
		id:          'ws_server_data_buffer'
		path:        '/ws'
		query:       {
			'serverId':     server_id
			'role':         'server'
			'v':            '2'
			'connectionId': connection_id
		}
		headers:     {
			'host':          'relay.test'
			'authorization': 'Bearer paseo-test-secret'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_server_data_buffer'
		trace_id:    'trace_ws_server_data_buffer'
		rooms:       []string{}
		metadata:    map[string]string{}
	}) or { panic(err) }
	assert server_data_open.accepted
	assert server_data_open.commands.any(it.event == 'send'
		&& it.target_id == 'ws_server_data_buffer' && it.data.contains('"type":"hello"'))
	state_after := executor.dispatch_http(mut app, exec.HttpLogicDispatchRequest{
		method:      'GET'
		path:        '/state'
		req:         http.Request{
			method: .get
			url:    '/state'
			host:   'relay.test'
			header: http.new_header_from_map({.authorization: 'Bearer paseo-test-secret'})
		}
		remote_addr: '127.0.0.1'
		trace_id:    'trace_state_after_flush'
		request_id:  'req_state_after_flush'
	}) or { panic(err) }
	assert state_after.response.body.contains('"pendingCount":0')
	assert state_after.response.body.contains('"drainingCount":1')
}

fn test_inproc_vjsx_executor_repo_paseo_relay_nudges_control_when_server_data_does_not_arrive() {
	app_file := os.join_path(os.dir(@FILE), '..', 'examples', 'paseo-relay', 'app.mts')
	assert os.exists(app_file)
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		variables:       paseo_test_variables()
		thread_count:    1
		app_entry:       app_file
		module_root:     os.dir(app_file)
		runtime_profile: 'node'
	})
	defer {
		executor.close()
	}
	mut app := App{
		protocols: ProtocolRuntimeHub{
			runtime_config_json: '{"relay":{"controlNudgeDelayMs":20,"controlResetDelayMs":200}}'
		}
		websocket: WebSocketRuntime{
			state: ws.HubState{
				conns:        map[string]ws.HubConn{}
				room_members: map[string]map[string]bool{}
				conn_rooms:   map[string]map[string]bool{}
				conn_meta:    map[string]map[string]string{}
				pending:      map[string][]ws.HubPendingMessage{}
			}
		}
	}
	mut facade7 := app.as_facade()
	// A real ingress reserves the registration before invoking the open callback.
	// Keep it opening so timer sends can be observed in the pending queue.
	app.websocket.state.reserve_dispatch_open('ws_control_nudge', &ws.DispatchConnState{})
	server_id := 'srv_nudge_demo'
	control_open := executor.dispatch_websocket_event(mut facade7, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'open'
		id:          'ws_control_nudge'
		path:        '/ws'
		query:       {
			'serverId': server_id
			'role':     'server'
			'v':        '2'
		}
		headers:     {
			'host':          'relay.test'
			'authorization': 'Bearer paseo-test-secret'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_control_nudge'
		trace_id:    'trace_ws_control_nudge'
		rooms:       []string{}
		metadata:    map[string]string{}
	}) or { panic(err) }
	assert control_open.accepted
	client_open := executor.dispatch_websocket_event(mut facade7, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'open'
		id:          'ws_client_nudge'
		path:        '/ws'
		query:       {
			'serverId':     server_id
			'role':         'client'
			'v':            '2'
			'connectionId': 'conn_nudge_demo'
		}
		headers:     {
			'host':          'relay.test'
			'authorization': 'Bearer paseo-test-secret'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_client_nudge'
		trace_id:    'trace_ws_client_nudge'
		rooms:       []string{}
		metadata:    map[string]string{}
	}) or { panic(err) }
	assert client_open.accepted
	assert client_open.commands.any(it.event == 'send' && it.target_id == 'ws_control_nudge'
		&& it.data.contains('"type":"connected"'))
	deadline := time.now().add(2 * time.second)
	mut synced := false
	for !synced && time.now() < deadline {
		app.websocket.state.mu.@lock()
		pending := app.websocket.state.pending['ws_control_nudge'] or { []ws.HubPendingMessage{} }
		synced = pending.any(it.data.contains('"type":"sync"') && it.data.contains('"conn_nudge_demo"'))
		app.websocket.state.mu.unlock()
		if !synced {
			time.sleep(time.millisecond)
		}
	}
	assert synced
}

fn test_inproc_vjsx_executor_repo_paseo_relay_disconnects_server_data_on_last_client_close() {
	app_file := os.join_path(os.dir(@FILE), '..', 'examples', 'paseo-relay', 'app.mts')
	assert os.exists(app_file)
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		variables:       paseo_test_variables()
		thread_count:    1
		app_entry:       app_file
		module_root:     os.dir(app_file)
		runtime_profile: 'node'
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	server_id := 'srv_disconnect_demo'
	connection_id := 'conn_disconnect_demo'
	_ = executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'open'
		id:          'ws_control_disconnect'
		path:        '/ws'
		query:       {
			'serverId': server_id
			'role':     'server'
			'v':        '2'
		}
		headers:     {
			'host':          'relay.test'
			'authorization': 'Bearer paseo-test-secret'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_control_disconnect'
		trace_id:    'trace_ws_control_disconnect'
		rooms:       []string{}
		metadata:    map[string]string{}
	}) or { panic(err) }
	_ = executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'open'
		id:          'ws_server_data_disconnect'
		path:        '/ws'
		query:       {
			'serverId':     server_id
			'role':         'server'
			'v':            '2'
			'connectionId': connection_id
		}
		headers:     {
			'host':          'relay.test'
			'authorization': 'Bearer paseo-test-secret'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_server_data_disconnect'
		trace_id:    'trace_ws_server_data_disconnect'
		rooms:       []string{}
		metadata:    map[string]string{}
	}) or { panic(err) }
	_ = executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'open'
		id:          'ws_client_disconnect'
		path:        '/ws'
		query:       {
			'serverId':     server_id
			'role':         'client'
			'v':            '2'
			'connectionId': connection_id
		}
		headers:     {
			'host':          'relay.test'
			'authorization': 'Bearer paseo-test-secret'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_client_disconnect'
		trace_id:    'trace_ws_client_disconnect'
		rooms:       []string{}
		metadata:    map[string]string{}
	}) or { panic(err) }
	client_close := executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'close'
		id:          'ws_client_disconnect'
		path:        '/ws'
		query:       map[string]string{}
		headers:     {
			'host': 'relay.test'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_client_disconnect'
		trace_id:    'trace_ws_client_disconnect'
		code:        1000
		reason:      'Normal closure'
		rooms:       ['relay:session:${server_id}', 'relay:conn:${server_id}:${connection_id}']
		metadata:    {
			'relay_server_id':     server_id
			'relay_version':       '2'
			'relay_role':          'client'
			'relay_connection_id': connection_id
		}
	}) or { panic(err) }
	assert client_close.closed
	assert client_close.commands.any(it.event == 'close'
		&& it.target_id == 'ws_server_data_disconnect' && it.reason == 'Client disconnected')
	assert client_close.commands.any(it.event == 'send' && it.target_id == 'ws_control_disconnect'
		&& it.data.contains('"type":"disconnected"'))
}

fn test_inproc_vjsx_executor_repo_paseo_relay_disconnects_clients_when_server_data_closes() {
	app_file := os.join_path(os.dir(@FILE), '..', 'examples', 'paseo-relay', 'app.mts')
	assert os.exists(app_file)
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		variables:       paseo_test_variables()
		thread_count:    1
		app_entry:       app_file
		module_root:     os.dir(app_file)
		runtime_profile: 'node'
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	server_id := 'srv_server_close_demo'
	connection_id := 'conn_server_close_demo'
	_ = executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'open'
		id:          'ws_server_data_server_close'
		path:        '/ws'
		query:       {
			'serverId':     server_id
			'role':         'server'
			'v':            '2'
			'connectionId': connection_id
		}
		headers:     {
			'host':          'relay.test'
			'authorization': 'Bearer paseo-test-secret'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_server_data_server_close'
		trace_id:    'trace_ws_server_data_server_close'
		rooms:       []string{}
		metadata:    map[string]string{}
	}) or { panic(err) }
	_ = executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'open'
		id:          'ws_client_server_close'
		path:        '/ws'
		query:       {
			'serverId':     server_id
			'role':         'client'
			'v':            '2'
			'connectionId': connection_id
		}
		headers:     {
			'host':          'relay.test'
			'authorization': 'Bearer paseo-test-secret'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_client_server_close'
		trace_id:    'trace_ws_client_server_close'
		rooms:       []string{}
		metadata:    map[string]string{}
	}) or { panic(err) }
	server_close := executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'close'
		id:          'ws_server_data_server_close'
		path:        '/ws'
		query:       map[string]string{}
		headers:     {
			'host': 'relay.test'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_server_data_server_close'
		trace_id:    'trace_ws_server_data_server_close'
		code:        1001
		reason:      'Server disconnected'
		rooms:       ['relay:session:${server_id}', 'relay:conn:${server_id}:${connection_id}']
		metadata:    {
			'relay_server_id':     server_id
			'relay_version':       '2'
			'relay_role':          'server-data'
			'relay_connection_id': connection_id
		}
	}) or { panic(err) }
	assert server_close.closed
	assert server_close.commands.any(it.event == 'close' && it.target_id == 'ws_client_server_close'
		&& it.code == 1012)
}

fn test_inproc_vjsx_executor_repo_paseo_relay_preserves_binary_opcode_on_flush() {
	app_file := os.join_path(os.dir(@FILE), '..', 'examples', 'paseo-relay', 'app.mts')
	assert os.exists(app_file)
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		variables:       paseo_test_variables()
		thread_count:    1
		app_entry:       app_file
		module_root:     os.dir(app_file)
		runtime_profile: 'node'
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	server_id := 'srv_binary_demo'
	connection_id := 'conn_binary_demo'
	_ = executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'open'
		id:          'ws_control_binary'
		path:        '/ws'
		query:       {
			'serverId': server_id
			'role':     'server'
			'v':        '2'
		}
		headers:     {
			'host':          'relay.test'
			'authorization': 'Bearer paseo-test-secret'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_control_binary'
		trace_id:    'trace_ws_control_binary'
		rooms:       []string{}
		metadata:    map[string]string{}
	}) or { panic(err) }
	_ = executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'open'
		id:          'ws_client_binary'
		path:        '/ws'
		query:       {
			'serverId':     server_id
			'role':         'client'
			'v':            '2'
			'connectionId': connection_id
		}
		headers:     {
			'host':          'relay.test'
			'authorization': 'Bearer paseo-test-secret'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_client_binary'
		trace_id:    'trace_ws_client_binary'
		rooms:       []string{}
		metadata:    map[string]string{}
	}) or { panic(err) }
	binary_data := base64.encode([u8(222), 173, 190, 239])
	buffered := executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'message'
		id:          'ws_client_binary'
		path:        '/ws'
		query:       {
			'serverId':     server_id
			'role':         'client'
			'v':            '2'
			'connectionId': connection_id
		}
		headers:     {
			'host': 'relay.test'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_client_binary'
		trace_id:    'trace_ws_client_binary'
		opcode:      'binary'
		data:        binary_data
		rooms:       ['relay:session:${server_id}', 'relay:conn:${server_id}:${connection_id}']
		metadata:    {
			'relay_server_id':     server_id
			'relay_version':       '2'
			'relay_role':          'client'
			'relay_connection_id': connection_id
		}
	}) or { panic(err) }
	assert buffered.accepted
	assert buffered.commands.len == 0
	flushed := executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'open'
		id:          'ws_server_data_binary'
		path:        '/ws'
		query:       {
			'serverId':     server_id
			'role':         'server'
			'v':            '2'
			'connectionId': connection_id
		}
		headers:     {
			'host':          'relay.test'
			'authorization': 'Bearer paseo-test-secret'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_server_data_binary'
		trace_id:    'trace_ws_server_data_binary'
		rooms:       []string{}
		metadata:    map[string]string{}
	}) or { panic(err) }
	assert flushed.accepted
	assert flushed.commands.any(it.event == 'send' && it.target_id == 'ws_server_data_binary'
		&& it.opcode == 'binary' && it.data == binary_data)
}

fn test_inproc_vjsx_executor_repo_paseo_relay_restores_draining_frames_when_server_data_closes() {
	app_file := os.join_path(os.dir(@FILE), '..', 'examples', 'paseo-relay', 'app.mts')
	assert os.exists(app_file)
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		variables:       paseo_test_variables()
		thread_count:    1
		app_entry:       app_file
		module_root:     os.dir(app_file)
		runtime_profile: 'node'
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	server_id := 'srv_drain_restore_demo'
	connection_id := 'conn_drain_restore_demo'
	_ = executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'open'
		id:          'ws_control_drain_restore'
		path:        '/ws'
		query:       {
			'serverId': server_id
			'role':     'server'
			'v':        '2'
		}
		headers:     {
			'host':          'relay.test'
			'authorization': 'Bearer paseo-test-secret'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_control_drain_restore'
		trace_id:    'trace_ws_control_drain_restore'
		rooms:       []string{}
		metadata:    map[string]string{}
	}) or { panic(err) }
	_ = executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'open'
		id:          'ws_client_drain_restore'
		path:        '/ws'
		query:       {
			'serverId':     server_id
			'role':         'client'
			'v':            '2'
			'connectionId': connection_id
		}
		headers:     {
			'host':          'relay.test'
			'authorization': 'Bearer paseo-test-secret'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_client_drain_restore'
		trace_id:    'trace_ws_client_drain_restore'
		rooms:       []string{}
		metadata:    map[string]string{}
	}) or { panic(err) }
	_ = executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'message'
		id:          'ws_client_drain_restore'
		path:        '/ws'
		query:       {
			'serverId':     server_id
			'role':         'client'
			'v':            '2'
			'connectionId': connection_id
		}
		headers:     {
			'host': 'relay.test'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_client_drain_restore'
		trace_id:    'trace_ws_client_drain_restore'
		opcode:      'text'
		data:        '{"type":"restore-me"}'
		rooms:       ['relay:session:${server_id}', 'relay:conn:${server_id}:${connection_id}']
		metadata:    {
			'relay_server_id':     server_id
			'relay_version':       '2'
			'relay_role':          'client'
			'relay_connection_id': connection_id
		}
	}) or { panic(err) }
	_ = executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'open'
		id:          'ws_server_data_drain_restore'
		path:        '/ws'
		query:       {
			'serverId':     server_id
			'role':         'server'
			'v':            '2'
			'connectionId': connection_id
		}
		headers:     {
			'host':          'relay.test'
			'authorization': 'Bearer paseo-test-secret'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_server_data_drain_restore'
		trace_id:    'trace_ws_server_data_drain_restore'
		rooms:       []string{}
		metadata:    map[string]string{}
	}) or { panic(err) }
	before_close := executor.dispatch_http(mut app, exec.HttpLogicDispatchRequest{
		method:      'GET'
		path:        '/state'
		req:         http.Request{
			method: .get
			url:    '/state'
			host:   'relay.test'
			header: http.new_header_from_map({.authorization: 'Bearer paseo-test-secret'})
		}
		remote_addr: '127.0.0.1'
		trace_id:    'trace_state_before_drain_restore_close'
		request_id:  'req_state_before_drain_restore_close'
	}) or { panic(err) }
	assert before_close.response.body.contains('"pendingCount":0')
	assert before_close.response.body.contains('"drainingCount":1')
	_ = executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'close'
		id:          'ws_server_data_drain_restore'
		path:        '/ws'
		query:       map[string]string{}
		headers:     {
			'host': 'relay.test'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_server_data_drain_restore'
		trace_id:    'trace_ws_server_data_drain_restore'
		code:        1001
		reason:      'Server disconnected'
		rooms:       ['relay:session:${server_id}', 'relay:conn:${server_id}:${connection_id}']
		metadata:    {
			'relay_server_id':     server_id
			'relay_version':       '2'
			'relay_role':          'server-data'
			'relay_connection_id': connection_id
		}
	}) or { panic(err) }
	after_close := executor.dispatch_http(mut app, exec.HttpLogicDispatchRequest{
		method:      'GET'
		path:        '/state'
		req:         http.Request{
			method: .get
			url:    '/state'
			host:   'relay.test'
			header: http.new_header_from_map({.authorization: 'Bearer paseo-test-secret'})
		}
		remote_addr: '127.0.0.1'
		trace_id:    'trace_state_after_drain_restore_close'
		request_id:  'req_state_after_drain_restore_close'
	}) or { panic(err) }
	assert after_close.response.body.contains('"pendingCount":1')
	assert after_close.response.body.contains('"drainingCount":0')
}

fn test_inproc_vjsx_executor_repo_paseo_relay_replaces_existing_control_socket() {
	app_file := os.join_path(os.dir(@FILE), '..', 'examples', 'paseo-relay', 'app.mts')
	assert os.exists(app_file)
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		variables:       paseo_test_variables()
		thread_count:    1
		app_entry:       app_file
		module_root:     os.dir(app_file)
		runtime_profile: 'node'
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	server_id := 'srv_replace_control'
	_ = executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'open'
		id:          'ws_control_old'
		path:        '/ws'
		query:       {
			'serverId': server_id
			'role':     'server'
			'v':        '2'
		}
		headers:     {
			'host':          'relay.test'
			'authorization': 'Bearer paseo-test-secret'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_control_old'
		trace_id:    'trace_ws_control_old'
		rooms:       []string{}
		metadata:    map[string]string{}
	}) or { panic(err) }
	replaced := executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'open'
		id:          'ws_control_new'
		path:        '/ws'
		query:       {
			'serverId': server_id
			'role':     'server'
			'v':        '2'
		}
		headers:     {
			'host':          'relay.test'
			'authorization': 'Bearer paseo-test-secret'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_control_new'
		trace_id:    'trace_ws_control_new'
		rooms:       []string{}
		metadata:    map[string]string{}
	}) or { panic(err) }
	assert replaced.accepted
	assert replaced.commands.any(it.event == 'close' && it.target_id == 'ws_control_old'
		&& it.code == 1008)
}

fn test_inproc_vjsx_executor_repo_paseo_relay_replaces_existing_server_data_socket() {
	app_file := os.join_path(os.dir(@FILE), '..', 'examples', 'paseo-relay', 'app.mts')
	assert os.exists(app_file)
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		variables:       paseo_test_variables()
		thread_count:    1
		app_entry:       app_file
		module_root:     os.dir(app_file)
		runtime_profile: 'node'
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	server_id := 'srv_replace_data'
	connection_id := 'conn_replace_data'
	_ = executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'open'
		id:          'ws_server_data_old'
		path:        '/ws'
		query:       {
			'serverId':     server_id
			'role':         'server'
			'v':            '2'
			'connectionId': connection_id
		}
		headers:     {
			'host':          'relay.test'
			'authorization': 'Bearer paseo-test-secret'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_server_data_old'
		trace_id:    'trace_ws_server_data_old'
		rooms:       []string{}
		metadata:    map[string]string{}
	}) or { panic(err) }
	replaced := executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'open'
		id:          'ws_server_data_new'
		path:        '/ws'
		query:       {
			'serverId':     server_id
			'role':         'server'
			'v':            '2'
			'connectionId': connection_id
		}
		headers:     {
			'host':          'relay.test'
			'authorization': 'Bearer paseo-test-secret'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_server_data_new'
		trace_id:    'trace_ws_server_data_new'
		rooms:       []string{}
		metadata:    map[string]string{}
	}) or { panic(err) }
	assert replaced.accepted
	assert replaced.commands.any(it.event == 'close' && it.target_id == 'ws_server_data_old'
		&& it.code == 1008)
}

fn test_inproc_vjsx_executor_repo_paseo_relay_allows_multiple_clients_same_connection() {
	app_file := os.join_path(os.dir(@FILE), '..', 'examples', 'paseo-relay', 'app.mts')
	assert os.exists(app_file)
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		variables:       paseo_test_variables()
		thread_count:    1
		app_entry:       app_file
		module_root:     os.dir(app_file)
		runtime_profile: 'node'
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	server_id := 'srv_multi_client'
	connection_id := 'conn_multi_client'
	first := executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'open'
		id:          'ws_client_one'
		path:        '/ws'
		query:       {
			'serverId':     server_id
			'role':         'client'
			'v':            '2'
			'connectionId': connection_id
		}
		headers:     {
			'host':          'relay.test'
			'authorization': 'Bearer paseo-test-secret'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_client_one'
		trace_id:    'trace_ws_client_one'
		rooms:       []string{}
		metadata:    map[string]string{}
	}) or { panic(err) }
	assert first.accepted
	second := executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'open'
		id:          'ws_client_two'
		path:        '/ws'
		query:       {
			'serverId':     server_id
			'role':         'client'
			'v':            '2'
			'connectionId': connection_id
		}
		headers:     {
			'host':          'relay.test'
			'authorization': 'Bearer paseo-test-secret'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_client_two'
		trace_id:    'trace_ws_client_two'
		rooms:       []string{}
		metadata:    map[string]string{}
	}) or { panic(err) }
	assert second.accepted
	assert !second.commands.any(it.event == 'close' && it.target_id == 'ws_client_one')
	state := executor.dispatch_http(mut app, exec.HttpLogicDispatchRequest{
		method:      'GET'
		path:        '/state'
		req:         http.Request{
			method: .get
			url:    '/state'
			host:   'relay.test'
			header: http.new_header_from_map({.authorization: 'Bearer paseo-test-secret'})
		}
		remote_addr: '127.0.0.1'
		trace_id:    'trace_multi_client_state'
		request_id:  'req_multi_client_state'
	}) or { panic(err) }
	assert state.response.body.contains('"clientCount":2')
}

fn test_inproc_vjsx_executor_repo_paseo_relay_keeps_server_data_alive_if_other_clients_remain() {
	app_file := os.join_path(os.dir(@FILE), '..', 'examples', 'paseo-relay', 'app.mts')
	assert os.exists(app_file)
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		variables:       paseo_test_variables()
		thread_count:    1
		app_entry:       app_file
		module_root:     os.dir(app_file)
		runtime_profile: 'node'
	})
	defer {
		executor.close()
	}
	mut app := InProcTestApp{}
	server_id := 'srv_keep_data'
	connection_id := 'conn_keep_data'
	_ = executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'open'
		id:          'ws_control_keep'
		path:        '/ws'
		query:       {
			'serverId': server_id
			'role':     'server'
			'v':        '2'
		}
		headers:     {
			'host':          'relay.test'
			'authorization': 'Bearer paseo-test-secret'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_control_keep'
		trace_id:    'trace_ws_control_keep'
		rooms:       []string{}
		metadata:    map[string]string{}
	}) or { panic(err) }
	_ = executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'open'
		id:          'ws_server_data_keep'
		path:        '/ws'
		query:       {
			'serverId':     server_id
			'role':         'server'
			'v':            '2'
			'connectionId': connection_id
		}
		headers:     {
			'host':          'relay.test'
			'authorization': 'Bearer paseo-test-secret'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_server_data_keep'
		trace_id:    'trace_ws_server_data_keep'
		rooms:       []string{}
		metadata:    map[string]string{}
	}) or { panic(err) }
	_ = executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'open'
		id:          'ws_client_keep_one'
		path:        '/ws'
		query:       {
			'serverId':     server_id
			'role':         'client'
			'v':            '2'
			'connectionId': connection_id
		}
		headers:     {
			'host':          'relay.test'
			'authorization': 'Bearer paseo-test-secret'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_client_keep_one'
		trace_id:    'trace_ws_client_keep_one'
		rooms:       []string{}
		metadata:    map[string]string{}
	}) or { panic(err) }
	_ = executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'open'
		id:          'ws_client_keep_two'
		path:        '/ws'
		query:       {
			'serverId':     server_id
			'role':         'client'
			'v':            '2'
			'connectionId': connection_id
		}
		headers:     {
			'host':          'relay.test'
			'authorization': 'Bearer paseo-test-secret'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_client_keep_two'
		trace_id:    'trace_ws_client_keep_two'
		rooms:       []string{}
		metadata:    map[string]string{}
	}) or { panic(err) }
	closed_one := executor.dispatch_websocket_event(mut app, transport.WorkerWebSocketFrame{
		mode:        'websocket_dispatch'
		event:       'close'
		id:          'ws_client_keep_one'
		path:        '/ws'
		query:       map[string]string{}
		headers:     {
			'host': 'relay.test'
		}
		remote_addr: '127.0.0.1'
		request_id:  'req_ws_client_keep_one'
		trace_id:    'trace_ws_client_keep_one'
		code:        1000
		reason:      'Normal closure'
		rooms:       ['relay:session:${server_id}', 'relay:conn:${server_id}:${connection_id}']
		metadata:    {
			'relay_server_id':     server_id
			'relay_version':       '2'
			'relay_role':          'client'
			'relay_connection_id': connection_id
		}
	}) or { panic(err) }
	assert closed_one.closed
	assert !closed_one.commands.any(it.event == 'close' && it.target_id == 'ws_server_data_keep')
	assert !closed_one.commands.any(it.event == 'send' && it.target_id == 'ws_control_keep'
		&& it.data.contains('"type":"disconnected"'))
}
