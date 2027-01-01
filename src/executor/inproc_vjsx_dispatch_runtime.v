module executor

import net.http
import json2 as json
import crypto.hmac
import crypto.sha256
import net.urllib
import upstream.transport
import time
import vjsx


fn build_http_request_js_object(ctx &vjsx.Context, req HttpLogicDispatchRequest, fc ?&VjsxLaneFastCache) vjsx.Value {
	cache := fc or {
		return ctx.json_parse(InProcVjsxRequestPayload.build(req))
	}
	normalized_path, query_string := transport.WorkerHttpRequestCodec.normalize_request_target(req.path)
	safe_path := if query_string == '' { normalized_path } else { normalized_path.clone() }
	mut host := req.req.host
	mut port := ''
	if host == '' {
		host = req.req.header.get(.host) or { '' }
	}
	if host != '' {
		host, port = urllib.split_host_port(host)
	}
	scheme := req.req.header.get(.x_forwarded_proto) or { 'http' }
	proto_ver := req.req.version.str().trim_left('HTTP/')
	upper_method := req.method.to_upper()
	raw_method := req.req.method.str()

	obj := ctx.js_object()
	obj.set(cache.a_id, req.trace_id)
	obj.set(cache.a_trace_id, req.trace_id)
	obj.set(cache.a_method, upper_method)
	obj.set(cache.a_path, safe_path)
	obj.set(cache.a_body, req.req.data)
	obj.set(cache.a_scheme, scheme)
	obj.set(cache.a_host, host)
	obj.set(cache.a_port, port)
	obj.set(cache.a_protocol_version, proto_ver)
	obj.set(cache.a_remote_addr, req.remote_addr)

	query_obj := ctx.js_object()
	if query_string != '' {
		for k, v in transport.WorkerHttpRequestCodec.parse_query_map(query_string) {
			query_obj.set(k, v)
		}
	}
	obj.set(cache.a_query, query_obj)
	query_obj.free()

	hdr_obj := ctx.js_object()
	mut has_req_id := false
	for key in req.req.header.keys() {
		values := req.req.header.custom_values(key)
		if values.len == 0 {
			continue
		}
		lower_key := key.to_lower()
		if lower_key == 'x-vhttpd-trace-id' {
			continue
		}
		mut val := if lower_key == 'cookie' { values.join('; ') } else { values.join(', ') }
		if lower_key == 'x-request-id' {
			if val == '' {
				val = req.request_id
			}
			has_req_id = true
		}
		hdr_obj.set(lower_key, val)
	}
	if !has_req_id {
		hdr_obj.set(cache.a_x_request_id, req.request_id)
	}
	hdr_obj.set(cache.a_x_trace_id, req.trace_id)
	obj.set(cache.a_headers, hdr_obj)
	hdr_obj.free()

	cookie_obj := ctx.js_object()
	if req.req.header.contains(.cookie) {
		for cookie in http.read_cookies(req.req.header, '') {
			cookie_obj.set(cookie.name, cookie.value)
		}
	}
	obj.set(cache.a_cookies, cookie_obj)
	cookie_obj.free()

	attr_obj := ctx.js_object()
	obj.set(cache.a_attributes, attr_obj)
	attr_obj.free()

	srv_obj := ctx.js_object()
	srv_obj.set(cache.a_host, host)
	srv_obj.set(cache.a_port, port)
	srv_obj.set(cache.a_remote_addr, req.remote_addr)
	srv_obj.set(cache.a_method, raw_method)
	srv_obj.set(cache.a_url, req.req.url)
	obj.set(cache.a_server, srv_obj)
	srv_obj.free()

	uploaded_files := ctx.js_array()
	obj.set(cache.a_uploaded_files, uploaded_files)
	uploaded_files.free()

	return obj
}

fn (e InProcVjsxExecutor) dispatch_http_once(mut app EmbeddedHost, req HttpLogicDispatchRequest) !HttpLogicDispatchOutcome {
	e.bootstrap_placeholder()!
	queue_started := time.sys_mono_now()
	mut queue_finished := false
	defer {
		if !queue_finished {
			if mut timing := req.timing { timing.queue_ns += time.sys_mono_now() - queue_started; timing.queue_observed = true }
		}
	}
	lane := e.acquire_next_lane_tracked(e.facade_snapshot().config.lane_queue_timeout(),true)!
	if mut timing := req.timing { timing.queue_ns += time.sys_mono_now() - queue_started; timing.queue_observed = true }
	queue_finished = true
	idx := e.lane_index_by_id(lane.id)
	if idx < 0 {
		e.release_lane(lane.id)
		e.record_lane_error(lane.id, 'inproc_vjsx_executor_lane_not_found')
		return error('inproc_vjsx_executor_lane_not_found')
	}
	mut succeeded := false
	mut execution_ns := i64(-1)
	mut phases := http_phase_clock(req.timing)
	defer {
		phases.next('vjsx_finish')
		gc_ns := e.finish_lane_http_dispatch(idx, lane.id, succeeded, execution_ns)
		phases.finish()
		if gc_ns > 0 {
			if mut profile := phases.profile { profile.stages_ns['vjsx_gc'] += gc_ns }
		}
	}
	phases.next('vjsx_prepare')
	mut host, prepared_ok := e.prepare_lane_http_dispatch(idx, mut app, lane.id, req)
	if !prepared_ok {
		e.ensure_lane_host(idx) or {
			e.record_lane_error(lane.id, err.msg())
			return error(err.msg())
		}
		e.run_startup_hooks(mut app, idx, lane) or {
			e.record_lane_error(lane.id, err.msg())
			return error(err.msg())
		}
		host = e.enter_lane_http_request(idx, mut app, lane.id, req)
	}
	ctx := host.context()
	phases.next('vjsx_request')
	request_obj := build_http_request_js_object(ctx, req, host.fast_cache)
	if req.mcp {
		request_obj.set('mcp', true)
	}
	defer {
		request_obj.free()
	}
	dispatcher := host.http_dispatcher or { return error('inproc_vjsx_executor_missing_handler') }
	request_id := ctx.js_string(req.request_id)
	defer { request_id.free() }
	thread_token := begin_vjsx_http_thread()
	defer { end_vjsx_http_thread(thread_token) }
	vjsx_started := time.sys_mono_now()
	defer {
		execution_ns = i64(time.sys_mono_now() - vjsx_started)
		if mut timing := req.timing {
			timing.vjsx_ns += execution_ns
			timing.vjsx_observed = true
		}
	}
	phases.next('vjsx_handler')
	dispatch := host.call_handler(dispatcher, request_obj, request_id) or {
		if err.msg() == 'inproc_vjsx_executor_missing_http_handler'
			|| err.msg() == 'inproc_vjsx_executor_missing_handler' {
			e.record_lane_error(lane.id, 'inproc_vjsx_executor_missing_handler')
			return error('inproc_vjsx_executor_missing_handler')
		}
		e.record_lane_error(lane.id, err.msg())
		return error('inproc_vjsx_executor_handler_failed:${err.msg()}')
	}
	defer { dispatch.free() }
	if dispatch.is_undefined() {
		e.record_lane_error(lane.id, 'inproc_vjsx_executor_missing_handler')
		return error('inproc_vjsx_executor_missing_handler')
	}
	result := dispatch.get(0)
	defer {
		result.free()
	}
	mut response_val := result
	mut owns_resolved := false
	if result.is_promise() {
		phases.next('vjsx_promise')
		response_val = host.resolve_value(result) or {
			e.record_lane_error(lane.id, err.msg())
			return error('inproc_vjsx_executor_handler_failed:${err.msg()}')
		}
		owns_resolved = true
	}
	defer {
		if owns_resolved {
			response_val.free()
		}
	}
	session := host.session_handle() or { return error('inproc_vjsx_executor_session_missing') }
	phases.next('vjsx_response')
	// Response accessors can execute user code too.
	decode_turn := begin_vjsx_execution(session)
	defer { session.clear_deadline() }
	mut response := transport.WorkerResponse{}
	if response_val.is_undefined() || response_val.is_null() {
		js_ctx := dispatch.get(1)
		fallback := js_ctx.get('response')
		response = InProcVjsxResponseCodec.from_js_value_fast(fallback, req.request_id, host.fast_cache)
		fallback.free()
		js_ctx.free()
	} else {
		response = InProcVjsxResponseCodec.from_js_value_fast(response_val, req.request_id, host.fast_cache)
	}
	decode_turn.check() or {
		e.record_lane_error(lane.id, err.msg())
		return err
	}
	succeeded = true
	return HttpLogicDispatchOutcome{
		kind:     .response
		response: response
	}
}

pub fn (e InProcVjsxExecutor) dispatch_http_with_host(mut app EmbeddedHost, req HttpLogicDispatchRequest) !HttpLogicDispatchOutcome {
	e.remember_app(mut app)
	mut last_err := 'inproc_vjsx_executor_dispatch_failed'
	for attempt in 0 .. inproc_vjsx_dispatch_retry_attempts {
		outcome := e.dispatch_http_once(mut app, req) or {
			last_err = err.msg()
			if attempt + 1 < inproc_vjsx_dispatch_retry_attempts
				&& InProcVjsxError.should_retry_dispatch(last_err) {
				continue
			}
			return error(last_err)
		}
		return outcome
	}
	return error(last_err)
}

pub fn (e InProcVjsxExecutor) open_websocket_session_with_host(mut app EmbeddedHost, req WebSocketSessionOpenRequest) !WebSocketSessionOpenOutcome {
	e.remember_app(mut app)
	_ = app
	_ = req
	return InProcVjsxError.not_ready('open_websocket_session')
}

pub fn (e InProcVjsxExecutor) dispatch_stream_with_host(mut app EmbeddedHost, req transport.StreamDispatchRequest) !transport.StreamDispatchResponse {
	e.remember_app(mut app)
	_ = app
	_ = req
	return InProcVjsxError.not_ready('dispatch_stream')
}

// Declaring mcp_bearer_sha256 opts all MCP methods into live token checks.
pub fn (e InProcVjsxExecutor) mcp_authorized(headers map[string]string) bool {
	store := e.facade_snapshot().config.variables
	if store.managed_access() {
		return store.principal(headers['authorization'] or { '' }) != ''
	}
	if !store.declares('mcp_bearer_sha256') { return true }
	expected := store.lookup('mcp_bearer_sha256') or { return false }
	auth := headers['authorization'] or { return false }
	return auth.starts_with('Bearer ') && auth.len > 7
		&& hmac.equal(expected.bytes(), sha256.hexhash(auth[7..]).bytes())
}

pub fn (e InProcVjsxExecutor) dispatch_mcp_with_host(mut app EmbeddedHost, req transport.WorkerMcpDispatchRequest) !transport.WorkerMcpDispatchResponse {
	if !e.mcp_authorized(req.headers) {
		return transport.WorkerMcpDispatchResponse{handled: true, status: 401, body: '{"error":"Unauthorized"}'}
	}
	mut signals := e.state.mcp_signals
	first := e.mcp_once(mut app, req)!
	raw := first.headers['x-vhttpd-mcp-wait'] or { return first }
	wait := json.decode[McpWait](raw)!
	if wait.ms <= 0 || wait.ms > 60000 || wait.key == '' || !signals.reserve() {
		return transport.WorkerMcpDispatchResponse{handled:true,status:429,body:'{"error":"Wait unavailable"}'}
	}
	defer { signals.release_slot() }
	// The initial read has released the VJSX lane. Jobs can now commit and publish.
	start := time.sys_mono_now()
	for time.sys_mono_now() - start < i64(wait.ms)*1000000 && signals.version(wait.key,false) == wait.version {
		time.sleep(100*time.millisecond)
		e.state.mu.@lock()
		stopped := e.state.stopping || e.state.closed
		e.state.mu.unlock()
		if stopped { return error('mcp_session_unavailable') }
	}
	if !e.mcp_authorized(req.headers) {
		return transport.WorkerMcpDispatchResponse{handled:true,status:401,body:'{"error":"Unauthorized"}'}
	}
	return e.mcp_once(mut app,req)!
}

fn (e InProcVjsxExecutor) mcp_once(mut app EmbeddedHost, req transport.WorkerMcpDispatchRequest) !transport.WorkerMcpDispatchResponse {
	e.remember_app(mut app)
	// Reuse the lane lifecycle and promise pump, but never retry a tool call.
	out := e.dispatch_http_once(mut app, HttpLogicDispatchRequest{
		mcp: true
		method: 'POST'
		path: req.path
		original_path: req.path
		req: http.Request{
			method: .post
			url: req.path
			header: http.new_custom_header_from_map(req.headers)!
			data: req.body
		}
		remote_addr: req.remote_addr
		request_id: req.request_id
		trace_id: req.trace_id
	})!
	resp := out.response
	return transport.WorkerMcpDispatchResponse{
		mode: 'mcp'
		event: 'response'
		id: req.id
		handled: true
		status: resp.status
		body: resp.body
		headers: resp.headers
		protocol_version: resp.headers['mcp-protocol-version'] or { req.protocol_version }
	}
}
