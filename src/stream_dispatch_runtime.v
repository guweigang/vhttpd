module main

import upstream.transport
import time
import veb
import worker

struct HttpStreamChunkWriter {}

struct DispatchStreamSession {}

fn HttpStreamChunkWriter.write_dispatch_chunks(mut conn HttpStreamConnection, stream_type string, chunks []transport.StreamDispatchChunk) ! {
	for chunk in chunks {
		if stream_type == 'sse' {
			conn.write_sse(transport.WorkerStreamFrame{
				sse_id:    chunk.id
				sse_event: chunk.event
				sse_retry: chunk.retry
				data:      chunk.data
			})!
			continue
		}
		worker.WorkerHttpStreamWriter.write_chunk(mut conn, chunk.data)!
	}
}

fn DispatchStreamSession.best_effort_close(rt StreamRuntimeContext, req_id string, trace_id string, state map[string]string, reason string) {
	rt.dispatch_close(req_id, trace_id, state, reason) or { return }
}

fn HttpStreamRuntime.dispatch(rt StreamRuntimeContext, mut ctx Context, method string, path string, req_id string, trace_id string, remote_addr string) ?veb.Result {
	normalized_path, query_string := transport.WorkerHttpRequestCodec.normalize_request_target(path)
	query := transport.WorkerHttpRequestCodec.parse_query_map(query_string)
	headers := transport.WorkerHttpRequestCodec.header_map_from_request(ctx.req)
	start_ms := time.now().unix_milli()
	open_resp := rt.dispatch_open(method, normalized_path, ctx.req.data, remote_addr, req_id,
		trace_id, query, headers) or { return none }
	if failure := KernelDispatchFailureMapper.from_stream_response(open_resp) {
		return stream_runtime_render_open_failure(rt, mut ctx, http_ingress_request(method,
			path, path, '', remote_addr, req_id, trace_id, start_ms), failure)
	}
	if !open_resp.handled {
		return none
	}
	delivery := stream_dispatch_open_delivery_outcome(open_resp)
	mut conn := takeover_http_stream(mut ctx) or {
		DispatchStreamSession.best_effort_close(rt, req_id, trace_id, open_resp.state,
			'client_connection_unavailable')
		return ctx.server_error(err.msg())
	}
	// Once open is handled, this scope owns both the logical stream and HTTP socket.
	mut state := open_resp.state.clone()
	mut close_reason := 'completed'
	defer {
		DispatchStreamSession.best_effort_close(rt, req_id, trace_id, state, close_reason)
		conn.close() or {}
	}
	status := 200
	stream_type := delivery.metadata['stream_type'] or { 'sse' }
	content_type := delivery.headers['content-type'] or { 'text/event-stream' }
	mut response_headers := delivery.headers.clone()
	response_headers['x-request-id'] = req_id
	response_headers['x-vhttpd-trace-id'] = trace_id
	response_headers['x-vhttpd-stream-mode'] = 'dispatch'
	if stream_type == 'sse' {
		response_headers['x-accel-buffering'] = 'no'
		worker.WorkerHttpStreamWriter.write_headers_conn(mut conn, status, content_type,
			response_headers, false) or {
			close_reason = 'client_write_error'
			return veb.no_result()
		}
	} else {
		worker.WorkerHttpStreamWriter.write_headers_conn(mut conn, status, content_type,
			response_headers, true) or {
			close_reason = 'client_write_error'
			return veb.no_result()
		}
	}
	if method.to_upper() != 'HEAD' {
		HttpStreamChunkWriter.write_dispatch_chunks(mut conn, stream_type, open_resp.chunks) or {
			close_reason = 'client_write_error'
			return veb.no_result()
		}
	}
	// HEAD owns the opened logical stream, but never consumes its body.
	// Infinite streams must still reach the deferred close and socket release.
	mut done := open_resp.done || method.to_upper() == 'HEAD'
	for !done {
		next_resp := rt.dispatch_next(method, normalized_path, remote_addr, req_id, trace_id,
			query, headers, state) or {
			close_reason = 'transport_error'
			rt.emit('http.stream.error', {
				'method':      method.to_upper()
				'path':        transport.WorkerHttpRequestCodec.normalize_path(path)
				'request_id':  req_id
				'trace_id':    trace_id
				'error_class': 'transport_error'
				'error':       err.msg()
			})
			break
		}
		if failure := KernelDispatchFailureMapper.from_stream_response(next_resp) {
			close_reason = failure.error_class
			rt.emit('http.stream.error', {
				'method':      method.to_upper()
				'path':        transport.WorkerHttpRequestCodec.normalize_path(path)
				'request_id':  req_id
				'trace_id':    trace_id
				'error_class': failure.error_class
				'error':       failure.error
			})
			break
		}
		state = next_resp.state.clone()
		done = next_resp.done
		if method.to_upper() != 'HEAD' {
			HttpStreamChunkWriter.write_dispatch_chunks(mut conn, stream_type, next_resp.chunks) or {
				close_reason = 'client_write_error'
				return veb.no_result()
			}
		}
	}
	if stream_type != 'sse' && method.to_upper() != 'HEAD' {
		worker.WorkerHttpStreamWriter.write_final_chunk(mut conn) or { close_reason = 'client_write_error' }
	}
	rt.emit('http.request', {
		'method':          method.to_upper()
		'path':            transport.WorkerHttpRequestCodec.normalize_path(path)
		'status':          '${status}'
		'request_id':      req_id
		'trace_id':        trace_id
		'duration_ms':     '${time.now().unix_milli() - start_ms}'
		'response_mode':   'stream'
		'stream_strategy': 'dispatch'
		'stream_type':     stream_type
	})
	return veb.no_result()
}
