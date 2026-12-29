module main

import io
import net.http
import upstream.transport
import veb

// Called after parsing the request head, before veb buffers or parses the body.
fn (app &App) wants_stream_upload(req http.Request) bool {
	$if windows {
		return false
	}
	if req.method !in [.post, .put, .patch] || req.header.contains(.upgrade) { return false }
	if !req.header.contains(.transfer_encoding) {
		length := req.header.get(.content_length) or { return false }
		if length.i64() <= 1048576 && !req.header.contains(.expect) { return false }
	}
	view := app.http_dispatch_view()
	// The pre-body hook has no authenticated socket peer. Defer selection to ingress.
	if view.pipelines.http.source_enabled { return false }
	path, query := transport.normalize_request_target(req.url)
	rule := view.pipelines.match_http_request(HttpPipelineMatchRequest{
		method:            req.method.str()
		normalized_target: transport.normalize_path(path)
		query:             transport.parse_query_map(query)
		headers:           transport.header_map_from_request(req)
	}) or { return false }
	return view.plan.engines[rule.engine_id].kind == 'proxy' && rule.transform_refs.len == 0
}

// Reject overflow instead of silently saturating a wire length.
fn parse_upload_size(s string, base int) !i64 {
	if s == '' { return error_with_code('missing upload size', 400) }
	mut size := i64(0)
	for c in s {
		digit := match c {
			`0`...`9` { int(c - `0`) }
			`a`...`f` { int(c - `a`) + 10 }
			`A`...`F` { int(c - `A`) + 10 }
			else { return error_with_code('invalid upload size', 400) }
		}
		if digit >= base || size > (max_i64 - digit) / base {
			return error_with_code('invalid upload size', 400)
		}
		size = size * base + digit
	}
	return size
}

fn upload_length(h http.Header) !i64 {
	lengths := h.values(.content_length)
	if h.contains(.transfer_encoding) {
		if lengths.len != 0 || h.values(.transfer_encoding).map(it.to_lower()) != ['chunked'] {
			return error('invalid transfer encoding')
		}
		return -1
	}
	if lengths.len != 1 {
		return error('invalid upload length')
	}
	return parse_upload_size(lengths[0], 10)
}

fn prepare_proxy_upload(mut ctx Context, matched ?RuntimeRouteRule, proxy bool) ?veb.Result {
	$if vhttpd_upload ? {
		if !ctx.req.stream_body { return none }
		rule := matched or {
			ctx.res.set_status(.bad_request)
			return ctx.text('Upload route unavailable')
		}
		if !proxy || rule.transform_refs.len > 0 {
			ctx.res.set_status(.bad_request)
			return ctx.text('Upload route unavailable')
		}
		length := upload_length(ctx.req.header) or {
			ctx.res.set_status(.bad_request)
			return ctx.text('Invalid upload framing')
		}
		if rule.max_body_bytes > 0 && length > rule.max_body_bytes {
			ctx.res.set_status(.request_entity_too_large)
			return ctx.text('Payload Too Large')
		}
		expect := ctx.req.header.values(.expect)
		if expect.len > 0 && expect.map(it.to_lower()) != ['100-continue'] {
			ctx.res.set_status(.expectation_failed)
			return ctx.text('Expectation Failed')
		}
		ctx.req.upload_length = length
		ctx.req.upload = &ProxyUpload{
			ctx:    ctx
			length: length
			limit:  rule.max_body_bytes
			expect: expect.len > 0
			data:   ctx.req.stream_prefix
		}
	}
	return none
}

@[heap]
struct ProxyUpload {
	length i64
	limit  int
	expect bool
mut:
	ctx  &Context @[required]
	buf  []u8 = []u8{len: 32768}
	data []u8
	pos  int
}

fn (mut u ProxyUpload) refill() ! {
	if u.pos < u.data.len { return }
	$if vhttpd_upload ? {
		n := u.ctx.read_upload(mut u.buf) or { return error_with_code('upload read failed', 400) }
		if n <= 0 { return error_with_code('incomplete upload', 400) }
		u.data = u.buf[..n]
		u.pos = 0
	} $else {
		return error('upload unavailable')
	}
}

fn (mut u ProxyUpload) line() !string {
	mut line := []u8{cap: 16}
	for line.len < 8192 {
		u.refill()!
		c := u.data[u.pos]
		u.pos++
		if c == 10 {
			if line.len == 0 || line.last() != 13 { break }
			return line[..line.len - 1].bytestr()
		}
		line << c
	}
	return error_with_code('invalid chunk line', 400)
}

fn write_upload(mut writer io.Writer, data []u8) ! {
	mut off := 0
	for off < data.len {
		n := writer.write(data[off..])!
		if n <= 0 { return error('short upload write') }
		off += n
	}
}

fn (mut u ProxyUpload) forward(mut writer io.Writer, size i64) ! {
	mut remaining := size
	for remaining > 0 {
		u.refill()!
		avail := u.data.len - u.pos
		n := if remaining < avail { int(remaining) } else { avail }
		write_upload(mut writer, u.data[u.pos..u.pos + n])!
		u.pos += n
		remaining -= n
	}
}

fn (mut u ProxyUpload) send_upload(mut writer io.Writer) ! {
	$if vhttpd_upload ? {
		if u.expect { u.ctx.upload_continue()! }
	}
	if u.length >= 0 {
		u.forward(mut writer, u.length)!
		return
	}
	mut total := i64(0)
	for {
		digits := u.line()!.all_before(';').trim_space()
		size := parse_upload_size(digits, 16)!
		if size == 0 {
			// Consume bounded trailers locally. Never forward hop-by-hop metadata.
			mut budget := 8192
			for {
				trailer := u.line()!
				if trailer == '' { break }
				budget -= trailer.len + 2
				if budget < 0 || !trailer.contains(':') {
					return error_with_code('bad trailer', 400)
				}
			}
			write_upload(mut writer, '0\r\n\r\n'.bytes())!
			return
		}
		if size > max_i64 - total || (u.limit > 0 && size > u.limit - total) {
			return error_with_code('upload too large', 413)
		}
		total += size
		write_upload(mut writer, '${size:x}\r\n'.bytes())!
		u.forward(mut writer, size)!
		if u.line()! != '' { return error_with_code('bad chunk terminator', 400) }
		write_upload(mut writer, '\r\n'.bytes())!
	}
}
