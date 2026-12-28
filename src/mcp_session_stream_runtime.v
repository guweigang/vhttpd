module main

import api.mcp.protocol as mcp_protocol
import net
import executor
import time
import upstream.transport
import veb
import worker

@['/mcp'; get]
pub fn (mut app App) mcp_get(mut ctx Context) veb.Result {
	return HttpIngressRuntime.route(mut app, mut ctx, 'GET', ctx.req.url)
}

fn mcp_handle_get_http(mut app App, mut ctx Context) veb.Result {
	path := if ctx.req.url == '' { '/mcp' } else { ctx.req.url }
	req_id := HttpRequestIdentity.request_id(ctx, path)
	trace_id := HttpRequestIdentity.trace_id(ctx, path)
	headers := transport.WorkerHttpRequestCodec.header_map_from_request(ctx.req)
	start_ms := time.now().unix_milli()
	if !app.protocols.mcp.origin_allowed(headers) {
		return mcp_json_response(mut app, mut ctx, 'GET', path, req_id, trace_id, start_ms, 403,
			'{"error":"Forbidden Origin"}', 'origin_forbidden', map[string]string{})
	}
	mut session_id := headers['mcp-session-id'] or { '' }
	if session_id == '' {
		session_id = (ctx.query['session_id'] or { '' }).trim_space()
	}
	if session_id == '' {
		return mcp_json_response(mut app, mut ctx, 'GET', path, req_id, trace_id, start_ms, 400,
			'{"error":"Missing Mcp-Session-Id"}', 'missing_session_id', map[string]string{})
	}
	app.protocols.mcp.mu.@lock()
	app.protocols.mcp.expire_session_locked(session_id, time.now().unix())
	session := app.protocols.mcp.sessions[session_id] or { mcp_protocol.Session{} }
	app.protocols.mcp.mu.unlock()
	if session.id == '' {
		return mcp_json_response(mut app, mut ctx, 'GET', path, req_id, trace_id, start_ms, 404,
			'{"error":"Unknown Mcp-Session-Id"}', 'unknown_session_id', map[string]string{})
	}
	delivery := mcp_session_delivery_outcome(session_id, session.protocol_version)
	ctx.takeover_conn()
	ctx.conn.set_write_timeout(time.infinite)
	ctx.conn.set_read_timeout(time.infinite)
	mut response_headers := delivery.headers.clone()
	response_headers['x-request-id'] = req_id
	response_headers['x-vhttpd-trace-id'] = trace_id
	content_type := delivery.headers['content-type'] or { 'text/event-stream' }
	status := if delivery.status > 0 { delivery.status } else { 200 }
	mut conn := ctx.conn
	mut stream := app.protocols.mcp.attach_stream(session_id, conn) or {
		conn.close() or {}
		return veb.no_result()
	}
	mut handed_off := false
	defer {
		if !handed_off { app.protocols.mcp.finish_stream(session_id, mut stream) }
	}
	stream.start(fn [status, content_type, response_headers] (mut conn net.TcpConn) ! {
		worker.WorkerHttpStreamWriter.write_headers_conn(mut conn, status, content_type,
			response_headers, false)!
	}) or { return veb.no_result() }
	handed_off = true
	spawn McpRuntime.handle_session_stream(mut app, mut stream, session_id, req_id, trace_id, headers)
	return veb.no_result()
}

fn McpRuntime.handle_session_stream(mut app App, mut stream mcp_protocol.SessionStream, session_id string, req_id string, trace_id string,headers map[string]string) {
	engine := app.engine_runtime_snapshot().primary.logic_executor
	if engine is executor.InProcVjsxExecutor {
		mut signals := engine.state.mcp_signals
		mut owner := &app.protocols.mcp
		mut checked := time.now().unix()
		owner.run_checked_stream(session_id,mut stream,fn [mut owner,mut signals,session_id,engine,headers,mut checked] () bool {
			now := time.now().unix()
			if now != checked {
				if !engine.mcp_authorized(headers) { return false }
				checked = now
			}
			owner.refresh_resources(session_id,fn [mut signals] (key string) string {
				return signals.version(key,false)
			})
			return true
		})
	} else {
		app.protocols.mcp.run_stream(session_id, mut stream)
	}
	app.emit('http.request', {
		'method':        'GET'
		'path':          '/mcp'
		'status':        '200'
		'request_id':    req_id
		'trace_id':      trace_id
		'response_mode': 'mcp'
	})
}
