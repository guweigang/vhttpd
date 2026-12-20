module main

import executor as exec
import net.http
import os
import time

fn isolation_request(executor InProcVjsxExecutor, mut app InProcTestApp, path string) !string {
	outcome := executor.dispatch_http(mut app, exec.HttpLogicDispatchRequest{
		method:     'GET'
		path:       path
		req:        http.Request{ url: path, host: 'example.test' }
		request_id: path
	})!
	return outcome.response.body
}

fn test_vjsx_isolation_rebuilds_only_after_failure() ! {
	dir := os.join_path(os.temp_dir(), 'vhttpd-isolation-${os.getpid()}')
	os.mkdir_all(dir)!
	defer { os.rmdir_all(dir) or {} }
	entry := os.join_path(dir, 'handler.js')
	os.write_file(entry, '
	let counter = 0;
	globalThis.__vhttpd_handle = ctx => {
		counter++;
		switch (ctx.path) {
			case "/loop": while (true) {}
			case "/getter": return {get status() { while (true) {} }};
			case "/pending": return new Promise(() => {});
			case "/timer": return new Promise(resolve => setTimeout(() => resolve(ctx.text(String(counter))), 5));
			case "/memory": return ctx.text(String(new ArrayBuffer(64 * 1024 * 1024).byteLength));
			case "/microtask": return Promise.resolve().then(() => { while (true) {} });
			default: return ctx.text(String(counter));
		}
	};')!
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:         1
		app_entry:            entry
		runtime_profile:      'node'
		execution_timeout_ms: 150
		promise_timeout_ms:   80
		memory_limit_mb:      16
	})
	defer { executor.close() }
	mut app := InProcTestApp{}
	assert isolation_request(executor, mut app, '/ok')! == '1'
	for path, expected in {
		'/getter':    'execution_timeout'
		'/loop':      'execution_timeout'
		'/pending':   'promise_timeout'
		'/microtask': 'promise_timeout'
		'/memory':    'memory_limit'
	} {
		assert isolation_request(executor, mut app, '/timer')! == '2'
		start := time.sys_mono_now()
		mut failure := ''
		isolation_request(executor, mut app, path) or { failure = err.msg() }
		assert failure.contains(expected), '${path} got ${failure}'
		assert time.sys_mono_now() - start < 2000000000
		assert executor.lane_snapshot()[0].inflight == 0
		assert isolation_request(executor, mut app, '/ok')! == '1'
	}
	stats := executor.http_load_snapshot().vjsx_lanes[0]
	assert stats.execution_timeouts == 2
	assert stats.promise_timeouts == 2
	assert stats.memory_limit_errors == 1
	assert stats.rebuilds == 5
	assert stats.consecutive_failures == 0
	assert stats.backoff_activations == 0
}

fn test_vjsx_pending_top_level_await_releases_lane() ! {
	dir := os.join_path(os.temp_dir(), 'vhttpd-tla-${os.getpid()}')
	os.mkdir_all(dir)!
	defer { os.rmdir_all(dir) or {} }
	entry := os.join_path(dir, 'handler.mjs')
	os.write_file(entry, 'await new Promise(() => {}); export default ctx => ctx.text("never");')!
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count:       1
		app_entry:          entry
		promise_timeout_ms: 80
	})
	defer { executor.close() }
	mut app := InProcTestApp{}
	mut failure := ''
	isolation_request(executor, mut app, '/pending') or { failure = err.msg() }
	assert failure.contains('promise_timeout'), failure
	assert executor.lane_snapshot()[0].inflight == 0
	os.write_file(entry, 'await Promise.resolve(); export default ctx => ctx.text("ready");')!
	assert isolation_request(executor, mut app, '/ok')! == 'ready'
}

fn test_vjsx_recycles_at_request_limit_after_response() ! {
	dir := os.join_path(os.temp_dir(), 'vhttpd-recycle-${os.getpid()}')
	os.mkdir_all(dir)!
	defer { os.rmdir_all(dir) or {} }
	entry := os.join_path(dir, 'handler.js')
	os.write_file(entry, 'let n = 0; globalThis.__vhttpd_handle = ctx => ctx.text(String(++n));')!
	mut executor := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{
		thread_count: 1
		app_entry:    entry
		max_requests: 2
	})
	defer { executor.close() }
	mut app := InProcTestApp{}
	assert isolation_request(executor, mut app, '/ok')! == '1'
	assert isolation_request(executor, mut app, '/ok')! == '2'
	retired := executor.http_load_snapshot().vjsx_lanes[0]
	assert retired.memory_used_bytes == 0
	assert retired.request_limit_recycles == 1
	assert retired.runtime_requests == 0
	assert isolation_request(executor, mut app, '/ok')! == '1'
	stats := executor.http_load_snapshot().vjsx_lanes[0]
	assert stats.memory_used_bytes > 0
	assert stats.served_requests == 3
	assert stats.runtime_requests == 1
	assert stats.rebuilds == 1
	assert stats.last_rebuild_reason == 'max_requests'
	assert stats.failures == 0
	assert stats.turns == 3
	assert stats.http_executions == 3
	assert stats.http_execution_ns >= stats.max_http_execution_ns
	assert stats.max_http_execution_ns > 0
	assert stats.max_turn_ns > 0
}
