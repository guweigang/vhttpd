module executor

import bytes
import net
import net.http
import net.urllib
import time

pub struct ProxyTunnel {
pub:
	upstream  &net.TcpConn @[required]
	handshake string
	pending   []u8
}

fn upgrade_protocol(h http.Header) string {
	if !h.values(.connection).join(',').split(',').any(it.trim_space().to_lower() == 'upgrade') {
		return ''
	}
	return h.values(.upgrade).join(',').trim_space().to_lower()
}

pub fn (e ProxyExecutor) allows_upgrade(h http.Header) bool {
	return upgrade_protocol(h) in e.protocols
}

// Read only the HTTP head. A peer can send its first protocol frame in the same TCP read.
fn read_upgrade_head(mut conn net.TcpConn) !(http.Response, []u8) {
	mut buf := []u8{cap: 4096}
	mut chunk := []u8{len: 4096}
	conn.set_read_deadline(time.now().add(10 * time.second))
	defer { conn.set_read_deadline(time.Time{}) }
	for buf.len < 65536 {
		n := conn.read(mut chunk)!
		if n <= 0 { break }
		start := if buf.len > 3 { buf.len - 3 } else { 0 }
		buf << chunk[..n]
		pos := bytes.index(buf[start..], '\r\n\r\n'.bytes())
		if pos >= 0 {
			end := start + pos + 4
			if end > 65536 { break }
			return http.parse_response(buf[..end].bytestr())!, buf[end..].clone()
		}
	}
	return error('invalid proxy handshake')
}

pub fn (e ProxyExecutor) open_tunnel(req HttpLogicDispatchRequest) !ProxyTunnel {
	if !e.allows_upgrade(req.req.header) { return error('upgrade not allowed') }
	protocol := upgrade_protocol(req.req.header)
	mut out := e.outbound(req)!
	out.header.set(.connection, 'Upgrade')
	out.header.set(.upgrade, req.req.header.get(.upgrade) or { protocol })
	if out.data.len > 0 || out.method == .post {
		out.header.set(.content_length, out.data.len.str())
	}
	target := e.handler.config.target
	addr := if target.port() == '' {
		urllib.join_host_port(target.hostname(), '80')
	} else {
		target.host
	}
	mut conn := net.dial_tcp(addr)!
	mut transferred := false
	defer { if !transferred { conn.close() or {} } }
	conn.set_read_timeout(10 * time.second)
	conn.set_write_timeout(10 * time.second)
	conn.write_string('${out.method} ${req.path} HTTP/1.1\r\n${out.header.str()}\r\n${out.data}')!
	resp, pending := read_upgrade_head(mut conn)!
	if resp.status_code != 101 || upgrade_protocol(resp.header) != protocol {
		return error('upstream did not confirm requested upgrade')
	}
	mut h := resp.header
	strip_connection_headers(mut h)
	h.set(.connection, 'Upgrade')
	h.set(.upgrade, resp.header.get(.upgrade) or { protocol })
	conn.set_read_timeout(time.infinite)
	transferred = true
	return ProxyTunnel{ upstream: conn, handshake: 'HTTP/1.1 101 Switching Protocols\r\n${h.str()}\r\n', pending: pending }
}
