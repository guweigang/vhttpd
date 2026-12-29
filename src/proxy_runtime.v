module main

import executor
import net
import upstream.transport
import veb
import ws

// Explicit proxy and forward routes take precedence over built-in handlers and local WebSocket sessions.
fn (view HttpDispatchView) matches_proxy(ctx Context, method string, target string) bool {
	if target == '' { return false }
	path, query := transport.normalize_request_target(target)
	rule := view.pipelines.match_http_request(HttpPipelineMatchRequest{
		facts:             view.resolve_source(&ctx)
		method:            method
		normalized_target: transport.normalize_path(path)
		query:             transport.parse_query_map(query)
		headers:           transport.header_map_from_request(ctx.req)
		body:              ctx.req.data
	}) or { return false }
	// An explicit fixed denial must also win over built-in endpoints and upgrade handling.
	if view.pipelines.http.source_enabled && rule.executor == 'none' { return true }
	return rule.forward_listener != '' || view.plan.engines[rule.engine_id].kind == 'proxy'
}

fn proxy_upgrade(mut app App, mut ctx Context, proxy executor.ProxyExecutor, req executor.HttpLogicDispatchRequest) veb.Result {
	if !proxy.allows_upgrade(req.req.header) {
		ctx.res.set_status(.bad_request)
		return ctx.text('Unsupported Upgrade')
	}
	mut run := reserve_inbound_websocket(mut app, ctx) or { return inbound_websocket_unavailable(mut ctx) }
	tunnel := proxy.open_tunnel(req) or {
		run.finish()
		ctx.res.set_status(.bad_gateway)
		return ctx.text('Bad Gateway')
	}
	mut upstream := tunnel.upstream
	if !run.attach(upstream.sock.handle) {
		upstream.close() or {}
		run.finish()
		return inbound_websocket_unavailable(mut ctx)
	}
	mut client := takeover_inbound_websocket(mut ctx) or {
		upstream.close() or {}
		run.finish()
		return inbound_websocket_unavailable(mut ctx)
	}
	ctx.res.set_status(.switching_protocols)
	spawn serve_proxy_tunnel(mut run, mut client, tunnel)
	return veb.no_result()
}

fn pump_proxy_request(mut run ws.IngressRun, mut client ws.IngressConnection, mut upstream net.TcpConn) {
	defer { run.request_stop() }
	mut buf := []u8{len: 32768}
	for {
		n := client.read(mut buf) or { break }
		if n <= 0 { break }
		upstream.write(buf[..n]) or { break }
	}
}

// Either EOF interrupts both sockets. Join before freeing the borrowed TLS session.
fn serve_proxy_tunnel(mut run ws.IngressRun, mut client ws.IngressConnection, tunnel executor.ProxyTunnel) {
	mut upstream := tunnel.upstream
	defer {
		client.close() or {}
		upstream.close() or {}
		run.finish()
	}
	client.write_all(tunnel.handshake.bytes()) or { return }
	client.write_all(tunnel.pending) or { return }
	reader := spawn pump_proxy_request(mut run, mut client, mut upstream)
	mut buf := []u8{len: 32768}
	for {
		n := upstream.read(mut buf) or { break }
		if n <= 0 { break }
		client.write_all(buf[..n]) or { break }
	}
	run.request_stop()
	reader.wait()
}
