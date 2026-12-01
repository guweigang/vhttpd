module executor

import encoding.base64
import upstream.transport
import vjsx

struct InProcVjsxResponseCodec {}

fn InProcVjsxResponseCodec.headers_from_js_value(val vjsx.Value) map[string]string {
	mut out := map[string]string{}
	if val.is_undefined() || val.is_null() {
		return out
	}
	props := val.property_names() or { return out }
	for prop in props {
		a := prop.atom
		if !prop.is_enumerable {
			a.free()
			continue
		}
		prop_val := val.get(a)
		if !prop_val.is_undefined() && !prop_val.is_null() {
			key := a.str()
			out[key] = prop_val.to_string()
		}
		prop_val.free()
		a.free()
	}
	return out
}

fn InProcVjsxResponseCodec.from_js_value(val vjsx.Value, req_id string) transport.WorkerResponse {
	if val.is_string() {
		return transport.WorkerResponse{
			id:      req_id
			status:  200
			body:    val.to_string()
			headers: {
				'content-type': 'text/plain; charset=utf-8'
			}
		}
	}
	mut status := 200
	mut body := ''
	mut headers := map[string]string{}
	status_val := val.get('status')
	defer {
		status_val.free()
	}
	if !status_val.is_undefined() {
		status = status_val.to_int()
	}
	body_val := val.get('body')
	defer {
		body_val.free()
	}
	if !body_val.is_undefined() && !body_val.is_null() {
		body = body_val.to_string()
	}
	// JSON is the JS/native envelope. Explicit base64 preserves every byte,
	// including NUL and non-UTF-8 content, without String(Uint8Array) coercion.
	binary_val := val.get('bodyBase64')
	defer { binary_val.free() }
	if !binary_val.is_undefined() {
		encoded := binary_val.to_string()
		if !binary_val.is_string() || encoded.len > 96 * 1024 * 1024 {
			return transport.WorkerResponse{ id: req_id, status: 500, body: 'invalid_binary_response' }
		}
		decoded := base64.decode(encoded)
		if base64.encode(decoded) != encoded {
			return transport.WorkerResponse{
				id:     req_id
				status: 500
				body:   'invalid_binary_response'
			}
		}
		body = decoded.bytestr()
	}
	headers_val := val.get('headers')
	defer {
		headers_val.free()
	}
	headers = InProcVjsxResponseCodec.headers_from_js_value(headers_val)
	if headers['content-type'] == '' && status !in [204, 304] {
		headers['content-type'] = 'text/plain; charset=utf-8'
	}
	return transport.WorkerResponse{
		id:      req_id
		status:  status
		body:    body
		headers: headers
	}
}

fn InProcVjsxResponseCodec.from_js_value_fast(val vjsx.Value, req_id string, fc ?&VjsxLaneFastCache) transport.WorkerResponse {
	cache := fc or {
		return InProcVjsxResponseCodec.from_js_value(val, req_id)
	}
	if val.is_string() {
		return transport.WorkerResponse{
			id:      req_id
			status:  200
			body:    val.to_string()
			headers: {
				'content-type': 'text/plain; charset=utf-8'
			}
		}
	}
	mut status := 200
	mut body := ''
	status_val := val.get(cache.a_status)
	if !status_val.is_undefined() {
		status = status_val.to_int()
	}
	status_val.free()

	body_val := val.get(cache.a_body)
	if !body_val.is_undefined() && !body_val.is_null() {
		body = body_val.to_string()
	}
	body_val.free()

	binary_val := val.get(cache.a_body_base64)
	if !binary_val.is_undefined() {
		encoded := binary_val.to_string()
		is_str := binary_val.is_string()
		binary_val.free()
		if !is_str || encoded.len > 96 * 1024 * 1024 {
			return transport.WorkerResponse{ id: req_id, status: 500, body: 'invalid_binary_response' }
		}
		decoded := base64.decode(encoded)
		if base64.encode(decoded) != encoded {
			return transport.WorkerResponse{
				id:     req_id
				status: 500
				body:   'invalid_binary_response'
			}
		}
		body = decoded.bytestr()
	} else {
		binary_val.free()
	}

	headers_val := val.get(cache.a_headers)
	mut headers := InProcVjsxResponseCodec.headers_from_js_value(headers_val)
	headers_val.free()
	if headers['content-type'] == '' && status !in [204, 304] {
		headers['content-type'] = 'text/plain; charset=utf-8'
	}
	return transport.WorkerResponse{
		id:      req_id
		status:  status
		body:    body
		headers: headers
	}
}
