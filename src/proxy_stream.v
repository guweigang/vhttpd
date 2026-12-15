module main

import net.http
import worker

// HTTP proxy streams preserve the upstream representation. Only the HTTP
// framing changes. No SSE records are parsed or regenerated.
@[heap]
struct ProxyStream {
	rule ?RuntimeRouteRule
mut:
	ctx     &Context @[required]
	conn    ?HttpStreamConnection
	chunked bool
}

fn (mut stream ProxyStream) start_stream(response http.Response, sse bool) ! {
	mut ctx := stream.ctx
	mut headers := response.header
	for name in ctx.res.header.unique_keys() {
		if !headers.contains_custom(name) {
			for value in ctx.res.header.custom_values(name) {
				headers.add_custom(name, value)!
			}
		}
	}
	ctx.res = http.Response{ ...response, header: headers }
	if rule := stream.rule {
		apply_route_response_headers(mut ctx, rule)
		if rule.cache_control != '' && !ctx.res.header.contains(.cache_control) {
			ctx.res.header.set(.cache_control, rule.cache_control)
		}
	}
	if sse && !ctx.res.header.contains(.cache_control) {
		ctx.res.header.set(.cache_control, 'no-cache')
	}
	ctx.res.header.set_custom('X-Accel-Buffering', 'no')!
	ctx.res.header.delete(.content_length)
	ctx.res.header.set(.connection, 'close')
	ctx.res.header.delete(.transfer_encoding)
	length := response.header.get(.content_length) or { '' }
	stream.chunked = sse || length == ''
	if stream.chunked {
		ctx.res.header.set(.transfer_encoding, 'chunked')
	} else {
		ctx.res.header.set(.content_length, length)
	}
	ctx.res.set_version(.v1_1)
	mut conn := takeover_http_stream(mut ctx)!
	stream.conn = conn
	write_proxy_bytes(mut conn, ctx.res.bytes())!
}

fn (mut stream ProxyStream) write_stream(data []u8) ! {
	mut conn := stream.conn or { return error('proxy stream unavailable') }
	if stream.chunked {
		worker.WorkerHttpStreamWriter.write_chunk(mut conn, data.bytestr())!
	} else {
		write_proxy_bytes(mut conn, data)!
	}
}

fn write_proxy_bytes(mut conn HttpStreamConnection, data []u8) ! {
	mut offset := 0
	for offset < data.len {
		n := conn.write(data[offset..])!
		if n <= 0 { return error('short proxy response write') }
		offset += n
	}
}

fn (mut stream ProxyStream) finish(success bool) {
	mut conn := stream.conn or { return }
	// An incomplete response must remain visibly truncated to the client.
	if success && stream.chunked { worker.WorkerHttpStreamWriter.write_final_chunk(mut conn) or {} }
	conn.close() or {}
}
