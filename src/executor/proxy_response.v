module executor

import bytes
import net.http
import strings
import strconv

// Borrowed only for the synchronous duration of dispatch_http.
pub interface ProxyStreamSink {
mut:
	start_stream(response http.Response, sse bool) !
	write_stream(data []u8) !
}

@[heap]
pub struct ProxyResponse {
	budget ?&ProxyBufferBudget
mut:
	reserved     i64
	overloaded   bool
	sink         ProxyStreamSink
	head         []u8
	headers_done bool
	body         strings.Builder = strings.new_builder(0)
	streaming    bool
	fixed_length ?u64
}

pub fn new_proxy_response(sink ProxyStreamSink) &ProxyResponse {
	return &ProxyResponse{ sink: sink }
}

pub fn new_budgeted_proxy_response(sink ProxyStreamSink, budget &ProxyBufferBudget) &ProxyResponse {
	return &ProxyResponse{ sink: sink, budget: budget }
}

// net.http reports wire bytes before reporting dechunked body bytes. Inspect
// only the first response head. Never issue a second request to probe the type.
fn proxy_response_progress(req &http.Request, chunk []u8, received u64) ! {
	mut state := unsafe { &ProxyResponse(req.user_ptr) }
	if received == u64(chunk.len) && (state.headers_done || state.head.len > 0) {
		// A pooled connection can be retried. Never splice responses together.
		return error('proxy response already started')
	}
	if !state.headers_done {
		start := if state.head.len > 3 { state.head.len - 3 } else { 0 }
		state.head << chunk
		pos := bytes.index(state.head[start..], '\r\n\r\n'.bytes())
		if pos < 0 {
			if state.head.len > 65536 { return error('proxy response headers too large') }
			return
		}
		end := start + pos + 4
		if end > 65536 { return error('proxy response headers too large') }
		state.headers_done = true
		response, length := proxy_response_head(state.head[..end].bytestr())!
		state.fixed_length = length
		if req.method != .head && should_stream_response(response, length) {
			state.sink.start_stream(response, is_event_stream(response))!
			state.streaming = true
		}
		state.head = []u8{}
	}
	if !state.streaming { check_proxy_size(req, chunk, received)! }
}

// parse_response expects a complete, encoded body. Exclude encoding fields
// during header parsing, then restore the representation's Content-Encoding.
fn proxy_response_head(raw string) !(http.Response, ?u64) {
	lines := raw.split('\r\n')
	mut filtered := [lines[0]]
	mut encodings := []string{}
	mut chunked := false
	for line in lines[1..] {
		match line.all_before(':').trim_space().to_lower() {
			'transfer-encoding' {
				if chunked || line.all_after(':').trim_space().to_lower() != 'chunked' {
					return error('unsupported upstream transfer coding')
				}
				chunked = true
			}
			'content-encoding' { encodings << line.all_after(':').trim_space() }
			else { filtered << line }
		}
	}
	// net.http requires at least one field after the status line, even when
	// the only upstream header was Transfer-Encoding. This field is stripped below.
	if filtered.len == 3 { filtered.insert(1, 'Connection: close') }
	mut resp := http.parse_response(filtered.join('\r\n'))!
	for encoding in encodings { resp.header.add(.content_encoding, encoding) }
	lengths := resp.header.values(.content_length)
	mut length := ?u64(none)
	if lengths.len > 0 {
		value := lengths[0].trim_space()
		if chunked || lengths.len != 1 || value == '' || value.bytes().any(!it.is_digit()) {
			return error('invalid upstream response length')
		}
		length = strconv.parse_uint(value, 10, 64)!
	}
	strip_connection_headers(mut resp.header)
	if size := length { resp.header.set(.content_length, size.str()) }
	return resp, length
}

fn is_event_stream(resp http.Response) bool {
	ctype := resp.header.get(.content_type) or { return false }
	return resp.status_code == 200 && ctype.all_before(';').trim_space().to_lower() == 'text/event-stream'
}

fn should_stream_response(resp http.Response, length ?u64) bool {
	if resp.status_code !in 200 .. 300 || resp.status_code in [204, 205] { return false }
	disposition := resp.header.get(.content_disposition) or { '' }
	if resp.status_code == 206 || is_event_stream(resp)
		|| disposition.all_before(';').trim_space().to_lower() == 'attachment' {
		return true
	}
	size := length or { return true }
	return size > 1024 * 1024
}

fn proxy_response_body(req &http.Request, chunk []u8, received u64, _ u64, _ int) ! {
	if chunk.len == 0 { return }
	mut state := unsafe { &ProxyResponse(req.user_ptr) }
	if size := state.fixed_length {
		if received > size { return error('upstream exceeded declared length') }
	}
	if state.streaming {
		state.sink.write_stream(chunk)!
	} else {
		state.reserve_body(chunk.len)!
		state.body.write(chunk)!
	}
}
