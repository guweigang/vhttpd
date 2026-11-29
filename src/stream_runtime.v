module main

import upstream.transport
import executor
import veb

struct HttpStreamRuntime {}

interface StreamRuntimeHost {
mut:
	render_open_failure(mut ctx Context, req HttpIngressRequest, failure executor.KernelStreamDispatchFailure)
	emit(kind string, fields map[string]string)
	dispatch_open(method string, path string, body string, remote_addr string, req_id string, trace_id string, query map[string]string, headers map[string]string) !transport.StreamDispatchResponse
	dispatch_next(method string, path string, remote_addr string, req_id string, trace_id string, query map[string]string, headers map[string]string, state map[string]string) !transport.StreamDispatchResponse
	dispatch_close(req_id string, trace_id string, state map[string]string, reason string) !transport.StreamDispatchResponse
}

struct StreamRuntimeContext {
	host                   ?StreamRuntimeHost
	render_open_failure_fn fn (mut Context, HttpIngressRequest, executor.KernelStreamDispatchFailure) veb.Result @[required]
	emit_fn                fn (string, map[string]string) @[required]
	dispatch_open_fn       fn (string, string, string, string, string, string, map[string]string, map[string]string) !transport.StreamDispatchResponse            @[required]
	dispatch_next_fn       fn (string, string, string, string, string, map[string]string, map[string]string, map[string]string) !transport.StreamDispatchResponse @[required]
	dispatch_close_fn      fn (string, string, map[string]string, string) !transport.StreamDispatchResponse @[required]
}

fn stream_runtime_render_open_failure(rt StreamRuntimeContext, mut ctx Context, req HttpIngressRequest, failure executor.KernelStreamDispatchFailure) veb.Result {
	if mut host := rt.host {
		host.render_open_failure(mut ctx, req, failure)
		return veb.no_result()
	}
	return rt.render_open_failure_fn(mut ctx, req, failure)
}

fn (rt StreamRuntimeContext) emit(kind string, fields map[string]string) {
	if mut host := rt.host {
		host.emit(kind, fields)
		return
	}
	rt.emit_fn(kind, fields)
}

fn (rt StreamRuntimeContext) dispatch_open(method string, path string, body string, remote_addr string, req_id string, trace_id string, query map[string]string, headers map[string]string) !transport.StreamDispatchResponse {
	if mut host := rt.host {
		return host.dispatch_open(method, path, body, remote_addr, req_id, trace_id, query, headers)
	}
	return rt.dispatch_open_fn(method, path, body, remote_addr, req_id, trace_id, query, headers)
}

fn (rt StreamRuntimeContext) dispatch_next(method string, path string, remote_addr string, req_id string, trace_id string, query map[string]string, headers map[string]string, state map[string]string) !transport.StreamDispatchResponse {
	if mut host := rt.host {
		return host.dispatch_next(method, path, remote_addr, req_id, trace_id, query, headers, state)
	}
	return rt.dispatch_next_fn(method, path, remote_addr, req_id, trace_id, query, headers, state)
}

fn (rt StreamRuntimeContext) dispatch_close(req_id string, trace_id string, state map[string]string, reason string) !transport.StreamDispatchResponse {
	if mut host := rt.host { return host.dispatch_close(req_id, trace_id, state, reason) }
	return rt.dispatch_close_fn(req_id, trace_id, state, reason)
}

fn stream_runtime_missing_open(_ string, _ string, _ string, _ string, _ string, _ string, _ map[string]string, _ map[string]string) !transport.StreamDispatchResponse {
	return error('stream_runtime_host_missing')
}

fn stream_runtime_missing_next(_ string, _ string, _ string, _ string, _ string, _ map[string]string, _ map[string]string, _ map[string]string) !transport.StreamDispatchResponse {
	return error('stream_runtime_host_missing')
}

fn stream_runtime_missing_close(_ string, _ string, _ map[string]string, _ string) !transport.StreamDispatchResponse {
	return error('stream_runtime_host_missing')
}

fn stream_runtime_missing_render(mut ctx Context, _ HttpIngressRequest, _ executor.KernelStreamDispatchFailure) veb.Result {
	return ctx.server_error('stream_runtime_host_missing')
}
