module worker

import upstream.transport
import json2 as json
import log

pub struct DispatchRuntime {}

fn missing_worker_connection() !WorkerBackendConnection {
	return error('worker_request_host_missing')
}

fn discard_worker_socket(_path string) {}

pub struct DispatchContext {
pub:
	host       ?BackendRequestHost
	open_fn    fn () !WorkerBackendConnection = missing_worker_connection
	finish_fn  fn (string) = discard_worker_socket
	timeout_ms int
}

pub fn (ctx DispatchContext) open() !WorkerBackendConnection {
	if mut host := ctx.host { return host.open() }
	return ctx.open_fn()
}

pub fn (ctx DispatchContext) finished(socket_path string) {
	if mut host := ctx.host {
		host.finish(socket_path)
		return
	}
	ctx.finish_fn(socket_path)
}

pub fn DispatchRuntime.stream(ctx DispatchContext, req transport.StreamDispatchRequest) !transport.StreamDispatchResponse {
	mut worker_conn := ctx.open()!
	defer {
		worker_conn.close()
		ctx.finished(worker_conn.socket_path)
	}
	worker_conn.apply_read_timeout(ctx.timeout_ms)
	worker_conn.write_json(req)!
	return worker_conn.read_stream_response()!
}

pub fn DispatchRuntime.mcp(ctx DispatchContext, req transport.WorkerMcpDispatchRequest) !transport.WorkerMcpDispatchResponse {
	mut worker_conn := ctx.open()!
	defer {
		worker_conn.close()
		ctx.finished(worker_conn.socket_path)
	}
	worker_conn.apply_read_timeout(ctx.timeout_ms)
	worker_conn.write_json(req)!
	return worker_conn.read_mcp_response()!
}

pub fn DispatchRuntime.websocket_upstream(ctx DispatchContext, req transport.WorkerWebSocketUpstreamDispatchRequest) !transport.WorkerWebSocketUpstreamDispatchResponse {
	mut worker_conn := ctx.open()!
	defer {
		worker_conn.close()
		ctx.finished(worker_conn.socket_path)
	}
	worker_conn.apply_read_timeout(ctx.timeout_ms)
	raw_req := json.encode(req, escape_unicode: true, time_as_unix: true)
	log.info('[worker-transport] 📤 dispatching websocket_upstream: ${raw_req}')
	worker_conn.write_payload(raw_req)!
	return worker_conn.read_websocket_upstream_response()!
}

pub fn DispatchRuntime.websocket_event(ctx DispatchContext, frame transport.WorkerWebSocketFrame) !transport.WorkerWebSocketDispatchResponse {
	mut worker_conn := ctx.open()!
	defer {
		worker_conn.close()
		ctx.finished(worker_conn.socket_path)
	}
	worker_conn.apply_read_timeout(ctx.timeout_ms)
	worker_conn.write_websocket_frame(frame)!
	return worker_conn.read_websocket_dispatch_response()!
}
