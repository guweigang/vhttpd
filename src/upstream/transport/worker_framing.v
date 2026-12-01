module transport

import json2 as json
import net.http
import net.unix
import net.urllib
import strings

// ── Frame I/O ──

pub fn write_frame(mut conn unix.StreamConn, payload string) ! {
	WorkerFrameCodec.write(mut conn, payload)!
}

pub fn WorkerFrameCodec.write(mut conn unix.StreamConn, payload string) ! {
	size := payload.len
	mut frame := []u8{len: 4 + size}
	frame[0] = u8((size >> 24) & 0xff)
	frame[1] = u8((size >> 16) & 0xff)
	frame[2] = u8((size >> 8) & 0xff)
	frame[3] = u8(size & 0xff)
	if size > 0 {
		unsafe {
			vmemcpy(&frame[4], payload.str, size)
		}
	}
	conn.write(frame)!
}

pub fn read_exact(mut conn unix.StreamConn, size int) ![]u8 {
	return WorkerFrameCodec.read_exact(mut conn, size)!
}

pub fn WorkerFrameCodec.read_exact(mut conn unix.StreamConn, size int) ![]u8 {
	mut out := []u8{len: size}
	mut read := 0
	for read < size {
		// A blocking Unix socket can enter recv before V checks its read timeout.
		conn.wait_for_read()!
		n := conn.read(mut out[read..])!
		if n <= 0 {
			return error('unexpected EOF')
		}
		read += n
	}
	return out
}

pub fn read_frame(mut conn unix.StreamConn) !string {
	return WorkerFrameCodec.read(mut conn)!
}

pub fn WorkerFrameCodec.read(mut conn unix.StreamConn) !string {
	body := WorkerFrameCodec.read_bytes(mut conn)!
	return body.bytestr()
}

pub fn read_frame_bytes(mut conn unix.StreamConn) ![]u8 {
	return WorkerFrameCodec.read_bytes(mut conn)!
}

pub fn WorkerFrameCodec.read_bytes(mut conn unix.StreamConn) ![]u8 {
	header := WorkerFrameCodec.read_exact(mut conn, 4)!
	size_u32 := (u32(header[0]) << 24) | (u32(header[1]) << 16) | (u32(header[2]) << 8) | u32(header[3])
	size := int(size_u32)
	if size <= 0 || size > 16 * 1024 * 1024 {
		return error('invalid frame size ${size}')
	}
	return WorkerFrameCodec.read_exact(mut conn, size)!
}

// ── URL / HTTP helpers ──

pub fn normalize_path(path string) string {
	return WorkerHttpRequestCodec.normalize_path(path)
}

pub fn WorkerHttpRequestCodec.normalize_path(path string) string {
	if path.len == 0 {
		return '/'
	}
	if path.starts_with('/') {
		return path
	}
	return '/${path}'
}

pub fn normalize_request_target(raw_path string) (string, string) {
	return WorkerHttpRequestCodec.normalize_request_target(raw_path)
}

pub fn WorkerHttpRequestCodec.normalize_request_target(raw_path string) (string, string) {
	path := WorkerHttpRequestCodec.normalize_path(raw_path)
	if !path.contains('?') {
		return path, ''
	}
	base := WorkerHttpRequestCodec.normalize_path(path.all_before('?'))
	query := path.all_after('?')
	return base, query
}

pub fn parse_query_map(query_str string) map[string]string {
	return WorkerHttpRequestCodec.parse_query_map(query_str)
}

pub fn WorkerHttpRequestCodec.parse_query_map(query_str string) map[string]string {
	mut out := map[string]string{}
	if query_str == '' {
		return out
	}
	values := urllib.parse_query(query_str) or { return out }
	for key, entries in values.to_map() {
		if entries.len == 0 {
			out[key] = ''
			continue
		}
		out[key] = entries[0]
	}
	return out
}

pub fn header_map_from_request(req http.Request) map[string]string {
	return WorkerHttpRequestCodec.header_map_from_request(req)
}

pub fn WorkerHttpRequestCodec.header_map_from_request(req http.Request) map[string]string {
	mut out := map[string]string{}
	for key in req.header.keys() {
		values := req.header.custom_values(key)
		if values.len == 0 {
			continue
		}
		lower_key := key.to_lower()
		if lower_key == 'cookie' {
			out[lower_key] = values.join('; ')
		} else {
			out[lower_key] = values.join(', ')
		}
	}
	return out
}

pub fn cookie_map_from_request(req http.Request) map[string]string {
	return WorkerHttpRequestCodec.cookie_map_from_request(req)
}

pub fn WorkerHttpRequestCodec.cookie_map_from_request(req http.Request) map[string]string {
	mut out := map[string]string{}
	for cookie in http.read_cookies(req.header, '') {
		out[cookie.name] = cookie.value
	}
	return out
}

pub fn server_map_from_request(req http.Request, remote_addr string) map[string]string {
	return WorkerHttpRequestCodec.server_map_from_request(req, remote_addr)
}

pub fn WorkerHttpRequestCodec.server_map_from_request(req http.Request, remote_addr string) map[string]string {
	mut host := req.host
	mut port := ''
	if host == '' {
		host = req.header.get(.host) or { '' }
	}
	if host != '' {
		host, port = urllib.split_host_port(host)
	}
	return {
		'host':        host
		'port':        port
		'remote_addr': remote_addr
		'method':      req.method.str()
		'url':         req.url
	}
}

// ── Worker request encoding ──

pub fn encode_worker_request(method string, path string, req http.Request, remote_addr string, trace_id string, req_id string) string {
	return WorkerHttpRequestCodec.encode_request(method, path, req, remote_addr, trace_id, req_id)
}

// Build the same logical envelope for the binary codec. JSON retains its
// direct encoder to avoid allocating intermediate header and server maps.
pub fn WorkerHttpRequestCodec.request_payload(method string, path string, req http.Request, remote_addr string, trace_id string, req_id string) WorkerRequestPayload {
	normalized_path, query_string := WorkerHttpRequestCodec.normalize_request_target(path)
	mut headers := WorkerHttpRequestCodec.header_map_from_request(req)
	if headers['x-request-id'] == '' {
		headers['x-request-id'] = req_id
	}
	headers['x-vhttpd-trace-id'] = trace_id
	server := WorkerHttpRequestCodec.server_map_from_request(req, remote_addr)
	return WorkerRequestPayload{
		id:               trace_id
		method:           method.to_upper()
		path:             normalized_path
		body:             req.data
		scheme:           req.header.get(.x_forwarded_proto) or { 'http' }
		host:             server['host']
		port:             server['port']
		protocol_version: req.version.str().trim_left('HTTP/')
		remote_addr:      remote_addr
		query:            WorkerHttpRequestCodec.parse_query_map(query_string)
		headers:          headers
		cookies:          WorkerHttpRequestCodec.cookie_map_from_request(req)
		server:           server
	}
}

fn append_json_escaped(mut sb strings.Builder, val string) {
	sb.write_u8(`"`)
	mut start := 0
	for i := 0; i < val.len; i++ {
		c := val[i]
		if c == `"` || c == `\\` || c < 0x20 {
			if i > start {
				sb.write_string(val[start..i])
			}
			match c {
				`"` { sb.write_string('\\"') }
				`\\` { sb.write_string('\\\\') }
				`\b` { sb.write_string('\\b') }
				`\f` { sb.write_string('\\f') }
				`\n` { sb.write_string('\\n') }
				`\r` { sb.write_string('\\r') }
				`\t` { sb.write_string('\\t') }
				else { sb.write_string('\\u00' + c.hex()) }
			}
			start = i + 1
		}
	}
	if start < val.len {
		sb.write_string(val[start..])
	}
	sb.write_u8(`"`)
}

fn append_json_string_map(mut sb strings.Builder, m map[string]string) {
	sb.write_u8(`{`)
	mut first := true
	for k, v in m {
		if !first {
			sb.write_u8(`,`)
		}
		first = false
		append_json_escaped(mut sb, k)
		sb.write_u8(`:`)
		append_json_escaped(mut sb, v)
	}
	sb.write_u8(`}`)
}

@[params]
pub struct WorkerHttpRequestOptions {
pub:
	keep_alive bool
}

pub fn WorkerHttpRequestCodec.encode_request(method string, path string, req http.Request, remote_addr string, trace_id string, req_id string, options WorkerHttpRequestOptions) string {
	normalized_path, query_string := WorkerHttpRequestCodec.normalize_request_target(path)
	mut host := req.host
	mut port := ''
	if host == '' {
		host = req.header.get(.host) or { '' }
	}
	if host != '' {
		host, port = urllib.split_host_port(host)
	}
	scheme := req.header.get(.x_forwarded_proto) or { 'http' }
	proto_ver := req.version.str().trim_left('HTTP/')
	upper_method := method.to_upper()

	mut sb := strings.new_builder(512 + req.data.len)
	sb.write_string('{"id":')
	append_json_escaped(mut sb, trace_id)
	sb.write_string(',"method":')
	append_json_escaped(mut sb, upper_method)
	sb.write_string(',"path":')
	append_json_escaped(mut sb, normalized_path)
	sb.write_string(',"body":')
	append_json_escaped(mut sb, req.data)
	sb.write_string(',"scheme":')
	append_json_escaped(mut sb, scheme)
	sb.write_string(',"host":')
	append_json_escaped(mut sb, host)
	sb.write_string(',"port":')
	append_json_escaped(mut sb, port)
	sb.write_string(',"protocol_version":')
	append_json_escaped(mut sb, proto_ver)
	sb.write_string(',"remote_addr":')
	append_json_escaped(mut sb, remote_addr)

	sb.write_string(',"query":')
	if query_string == '' {
		sb.write_string('{}')
	} else {
		append_json_string_map(mut sb, WorkerHttpRequestCodec.parse_query_map(query_string))
	}

	sb.write_string(',"headers":{')
	mut first_hdr := true
	mut has_req_id := false
	mut has_trace_id := false
	for key in req.header.keys() {
		values := req.header.custom_values(key)
		if values.len == 0 {
			continue
		}
		lower_key := key.to_lower()
		if lower_key == 'x-vhttpd-trace-id' {
			has_trace_id = true
			continue
		}
		mut val := if lower_key == 'cookie' { values.join('; ') } else { values.join(', ') }
		if lower_key == 'x-request-id' {
			if val == '' {
				val = req_id
			}
			has_req_id = true
		}
		if !first_hdr {
			sb.write_u8(`,`)
		}
		first_hdr = false
		append_json_escaped(mut sb, lower_key)
		sb.write_u8(`:`)
		append_json_escaped(mut sb, val)
	}
	if !has_req_id {
		if !first_hdr { sb.write_u8(`,`) }
		first_hdr = false
		sb.write_string('"x-request-id":')
		append_json_escaped(mut sb, req_id)
	}
	if !has_trace_id || has_trace_id {
		if !first_hdr { sb.write_u8(`,`) }
		sb.write_string('"x-vhttpd-trace-id":')
		append_json_escaped(mut sb, trace_id)
	}
	sb.write_u8(`}`)

	sb.write_string(',"cookies":')
	if !req.header.contains(.cookie) {
		sb.write_string('{}')
	} else {
		append_json_string_map(mut sb, WorkerHttpRequestCodec.cookie_map_from_request(req))
	}

	sb.write_string(',"attributes":{},"server":{"host":')
	append_json_escaped(mut sb, host)
	sb.write_string(',"port":')
	append_json_escaped(mut sb, port)
	sb.write_string(',"remote_addr":')
	append_json_escaped(mut sb, remote_addr)
	sb.write_string(',"method":')
	append_json_escaped(mut sb, req.method.str())
	sb.write_string(',"url":')
	append_json_escaped(mut sb, req.url)
	sb.write_string('},"uploaded_files":[]')
	if options.keep_alive {
		sb.write_string(',"keep_alive":true')
	}
	sb.write_u8(`}`)
	return sb.str()
}

// ── Stream / Upstream plan decoding ──

pub fn try_decode_stream_start(raw string) ?WorkerStreamFrame {
	return WorkerStreamFrame.try_decode_start(raw)
}

pub fn WorkerStreamFrame.try_decode_start(raw string) ?WorkerStreamFrame {
	frame := json.decode[WorkerStreamFrame](raw) or { return none }
	if frame.mode == 'stream' && frame.event == 'start' {
		return frame
	}
	return none
}

pub fn try_decode_upstream_plan(raw string) ?WorkerUpstreamPlanFrame {
	return WorkerUpstreamPlanFrame.try_decode_start(raw)
}

pub fn WorkerUpstreamPlanFrame.try_decode_start(raw string) ?WorkerUpstreamPlanFrame {
	frame := json.decode[WorkerUpstreamPlanFrame](raw) or { return none }
	if ((frame.mode == 'stream' && frame.strategy == 'upstream_plan')
		|| frame.mode == 'upstream_plan') && frame.event == 'start' {
		return frame
	}
	return none
}
