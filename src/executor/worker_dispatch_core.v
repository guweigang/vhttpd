module executor

import connection_runtime
import json2 as json
import net.unix
import time
import upstream.transport

// Worker-backed HTTP and WebSocket algorithms depend only on their worker capabilities.


fn skip_ws(raw string, pos int) int {
	mut i := pos
	for i < raw.len && (raw[i] == ` ` || raw[i] == `\t` || raw[i] == `\n` || raw[i] == `\r`) {
		i++
	}
	return i
}

fn scan_json_string(raw string, pos int) ?(string, int) {
	if pos >= raw.len || raw[pos] != `"` {
		return none
	}
	mut i := pos + 1
	mut has_escape := false
	for i < raw.len {
		c := raw[i]
		if c == `\\` {
			has_escape = true
			i += 2
			continue
		}
		if c == `"` {
			if !has_escape {
				return raw[pos + 1..i], i + 1
			}
			// Fallback to json2 for escaped strings (\uXXXX, etc.)
			decoded := json.decode[string](raw[pos..i + 1]) or { return none }
			return decoded, i + 1
		}
		i++
	}
	return none
}

fn decode_worker_response_fast(raw string) ?transport.WorkerResponse {
	mut i := skip_ws(raw, 0)
	if i >= raw.len || raw[i] != `{` {
		return none
	}
	i++
	mut id := ''
	mut status := 0
	mut body := ''
	mut headers := map[string]string{}
	mut keep_alive := false
	for {
		i = skip_ws(raw, i)
		if i >= raw.len { return none }
		if raw[i] == `}` {
			return transport.WorkerResponse{
				id:      id
				status:  status
				body:    body
				headers: headers
				keep_alive: keep_alive
			}
		}
		if raw[i] == `,` {
			i++
			i = skip_ws(raw, i)
		}
		key, next_i := scan_json_string(raw, i) or { return none }
		i = skip_ws(raw, next_i)
		if i >= raw.len || raw[i] != `:` { return none }
		i = skip_ws(raw, i + 1)
		match key {
			'id' {
				val, ni := scan_json_string(raw, i) or { return none }
				id = val
				i = ni
			}
			'body' {
				val, ni := scan_json_string(raw, i) or { return none }
				body = val
				i = ni
			}
			'keep_alive' {
				if i + 4 <= raw.len && raw[i..i + 4] == 'true' {
					keep_alive = true
					i += 4
				} else if i + 5 <= raw.len && raw[i..i + 5] == 'false' {
					keep_alive = false
					i += 5
				} else {
					return none
				}
			}
			'status' {
				mut sign := 1
				if i < raw.len && raw[i] == `-` {
					sign = -1
					i++
				}
				start_d := i
				mut n := 0
				for i < raw.len && raw[i] >= `0` && raw[i] <= `9` {
					n = n * 10 + int(raw[i] - `0`)
					i++
				}
				if i == start_d { return none }
				status = sign * n
			}
			'headers' {
				if i < raw.len && raw[i] == `[` {
					// PHP empty array []
					i = skip_ws(raw, i + 1)
					if i >= raw.len || raw[i] != `]` { return none }
					i++
				} else if i < raw.len && raw[i] == `{` {
					i++
					for {
						i = skip_ws(raw, i)
						if i >= raw.len { return none }
						if raw[i] == `}` {
							i++
							break
						}
						if raw[i] == `,` {
							i = skip_ws(raw, i + 1)
						}
						hk, ni1 := scan_json_string(raw, i) or { return none }
						i = skip_ws(raw, ni1)
						if i >= raw.len || raw[i] != `:` { return none }
						i = skip_ws(raw, i + 1)
						hv, ni2 := scan_json_string(raw, i) or { return none }
						headers[hk] = hv
						i = ni2
					}
				} else {
					return none
				}
			}
			else {
				return none
			}
		}
	}
	return none
}

// Only the selected backend can reuse connections belonging to its slot generation.
pub interface WorkerHttpKeepAliveFacade {
	WorkerSocketFacade
mut:
	worker_backend_connect_http(path string) !&unix.StreamConn
	worker_backend_recycle_http(path string, conn &unix.StreamConn) bool
}

pub fn (e SocketWorkerExecutor) dispatch_http_with_worker_ports(mut socket_port WorkerSocketFacade, config_port WorkerBackendConfigFacade, req HttpLogicDispatchRequest) !HttpLogicDispatchOutcome {
	mut phases := http_phase_clock(req.timing)
	phases.next('worker_select')
	defer { phases.finish() }
	selected_socket := socket_port.worker_backend_select_socket_for_kind(e.kind())!
	phases.next('worker_connect')
	supports_keep_alive := socket_port is WorkerHttpKeepAliveFacade
	mut conn := connect_http_worker_socket(mut socket_port, selected_socket) or {
		socket_port.on_worker_request_released(selected_socket)
		return err
	}
	mut lease := new_worker_request_lease(mut socket_port, selected_socket)
	mut transferred := false
	mut reusable := false
	defer {
		phases.finish()
		if !transferred {
			mut recycled := false
			if reusable {
				if mut socket_port is WorkerHttpKeepAliveFacade {
					recycled = socket_port.worker_backend_recycle_http(selected_socket, conn)
				}
			}
			if !recycled {
				conn.close() or {}
			}
			lease.finish()
		}
	}
	read_timeout := config_port.worker_backend_read_timeout_ms_for_kind(e.kind())
	if read_timeout > 0 {
		conn.set_read_timeout(time.millisecond * read_timeout)
	}
	phases.next('worker_encode')
	payload := if e.binary_http {
		request := transport.WorkerHttpRequestCodec.request_payload(req.method, req.path, req.req,
			req.remote_addr, req.trace_id, req.request_id)
		transport.WorkerHttpBinaryCodec.encode_request(request, supports_keep_alive)
	} else {
		transport.WorkerHttpRequestCodec.encode_request(req.method, req.path, req.req,
			req.remote_addr, req.trace_id, req.request_id, keep_alive: supports_keep_alive)
	}
	// Once writing begins the worker may execute the request, even if no response arrives.
	phases.next('worker_write')
	transport.WorkerFrameCodec.write(mut conn, payload)!
	phases.next('worker_first_frame')
	first_frame := transport.WorkerFrameCodec.read_bytes(mut conn)!
	phases.next('worker_decode')
	if e.binary_http && transport.WorkerHttpBinaryCodec.matches(first_frame) {
		resp := transport.WorkerHttpBinaryCodec.decode_response(first_frame)!
		reusable = resp.keep_alive
		return HttpLogicDispatchOutcome{
			kind:     .response
			response: resp
		}
	}
	first_raw := first_frame.bytestr()
	if first_raw.contains('"stream"') {
		if start := transport.WorkerStreamFrame.try_decode_start(first_raw) {
			if !lease.retain_connection(conn) { return error('worker_request_lease_unavailable') }
			transferred = true
			return HttpLogicDispatchOutcome{
				kind:         .stream
				socket_path:  selected_socket
				stream_start: start
				conn:         conn
				lease:        lease
			}
		}
	}
	if first_raw.contains('"upstream_plan"') {
		if plan := transport.WorkerUpstreamPlanFrame.try_decode_start(first_raw) {
			reusable = plan.keep_alive
			return HttpLogicDispatchOutcome{
				kind:          .upstream_plan
				upstream_plan: plan
			}
		}
	}
	resp := decode_worker_response_fast(first_raw) or {
		json.decode[transport.WorkerResponse](first_raw) or {
			return error('transport_error: decode worker response failed')
		}
	}
	reusable = resp.keep_alive
	return HttpLogicDispatchOutcome{
		kind:     .response
		response: resp
	}
}

pub fn (e SocketWorkerExecutor) open_websocket_session_with_worker_ports(mut socket_port WorkerSocketFacade, config_port WorkerBackendConfigFacade, req WebSocketSessionOpenRequest) !WebSocketSessionOpenOutcome {
	selected_socket := socket_port.worker_backend_select_socket_queued()!
	mut worker_conn := connect_worker_socket(mut socket_port, selected_socket) or {
		socket_port.on_worker_request_released(selected_socket)
		return error(err.msg())
	}
	if !req.register_conn_fn(worker_conn.sock.handle) {
		worker_conn.close() or {}
		socket_port.on_worker_request_released(selected_socket)
		return error('websocket_session_stopping')
	}
	mut lease := new_worker_request_lease(mut socket_port, selected_socket)
	mut transferred := false
	defer {
		if !transferred {
			worker_conn.close() or {}
			lease.finish()
		}
	}
	read_timeout := config_port.worker_backend_read_timeout_ms()
	if read_timeout > 0 {
		worker_conn.set_read_timeout(time.millisecond * read_timeout)
	}
	accepted, status, body := socket_port.worker_websocket_open(mut worker_conn, req.req,
		req.remote_addr, req.path, req.request_id, req.trace_id) or {
		return error(err.msg())
	}
	if !accepted {
		return WebSocketSessionOpenOutcome{
			accepted: false
			status:   status
			body:     body
		}
	}
	if !lease.retain_connection(worker_conn) { return error('worker_request_lease_unavailable') }
	transferred = true
	return WebSocketSessionOpenOutcome{
		lease:       lease
		accepted:    true
		status:      status
		body:        body
		socket_path: selected_socket
		conn:        worker_conn
	}
}

pub fn (e PhpCgiExecutor) dispatch_http_with_worker_ports(mut socket_port WorkerSocketFacade, config_port WorkerBackendConfigFacade, req HttpLogicDispatchRequest) !HttpLogicDispatchOutcome {
	selected_socket := socket_port.worker_backend_select_socket_for_kind(e.kind())!
	mut conn := connect_worker_socket(mut socket_port, selected_socket) or {
		socket_port.on_worker_request_released(selected_socket)
		return error(err.msg())
	}
	mut lease := new_worker_request_lease(mut socket_port, selected_socket)
	defer {
		conn.close() or {}
		lease.finish()
	}
	read_timeout := config_port.worker_backend_read_timeout_ms_for_kind(e.kind())
	if read_timeout > 0 {
		conn.set_read_timeout(time.millisecond * read_timeout)
	}

	// FastCGI executors can run in an additional pool with its own env.
	env_overrides := config_port.worker_env_for_kind(e.kind())

	original_path := if req.original_path != '' { req.original_path } else { req.path }
	payload := transport.FastCgiCodec.encode_request(req.method, req.path, original_path, req.req,
		req.remote_addr, req.trace_id, req.request_id, env_overrides)

	conn.write_ptr(&payload[0], payload.len) or {
		return error(err.msg())
	}

	resp := transport.FastCgiCodec.decode_response(mut conn) or {
		return error('transport_error: decode fastcgi response failed: ${err.msg()}')
	}

	return HttpLogicDispatchOutcome{
		kind:     .response
		response: resp
	}
}

// Built-in request hosts fence dialing against slot retirement. Legacy custom
// socket-only hosts continue to use the native dial adapter.
pub interface WorkerConnectionFacade {
	WorkerSocketFacade
mut:
	worker_backend_connect_selected(path string) !&unix.StreamConn
}

fn connect_worker_socket(mut port WorkerSocketFacade, path string) !&unix.StreamConn {
	if mut port is WorkerConnectionFacade { return port.worker_backend_connect_selected(path) }
	return connection_runtime.dial_unix(path)
}

fn connect_http_worker_socket(mut socket_port WorkerSocketFacade, path string) !&unix.StreamConn {
	if mut socket_port is WorkerHttpKeepAliveFacade {
		return socket_port.worker_backend_connect_http(path)
	}
	return connect_worker_socket(mut socket_port, path)
}
