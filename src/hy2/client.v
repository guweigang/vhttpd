module hy2

import net
import net.quic
import time
import crypto.rand

pub struct Config {
pub:
	server      string
	server_name string
	ca_pem      string
	password    string
}

@[heap]
pub struct Client {
mut:
	pending []u8
	udp     &net.UdpConn
	conn    &quic.QuicConn
	h3      &quic.H3Conn
	buf     []u8
	next    u64
	closed  bool
	rx      int
	tx      int
}

fn now_ms() u64 {
	return time.sys_mono_now() / 1000000
}

pub fn (mut c Client) close() {
	if c.closed { return }
	c.conn.close(0, '')
	c.pump(0) or {}
	c.closed = true
	c.h3.free()
	c.udp.close() or {}
}

// Socket wakeups and QUIC loss timers have independent deadlines.
fn wait_budget(now u64, next u64, limit int) int {
	if now >= next { return 1 }
	if next - now >= u64(limit) * 1_000_000 { return limit }
	return int((next - now + 999_999) / 1_000_000)
}

fn (mut c Client) pump(wait_ms int) ![]quic.H3Event {
	if c.closed { return error('hy2: closed') }
	mut result := quic.H3PollResult{}
	// net.quic deadlines and RTTs are monotonic nanoseconds.
	now := time.sys_mono_now()
	if wait_ms <= 0 {
		result = c.h3.poll(none, now)!
	} else {
		// Give incoming ACKs a chance even when the previous timer remains due.
		ms := wait_budget(now, c.next, wait_ms)
		c.udp.set_read_timeout(ms * time.millisecond)
		n, _ := c.udp.read(mut c.buf) or {
			if err.code() != net.err_timed_out_code { return err }
			if time.sys_mono_now() < c.next { return []quic.H3Event{} }
			return c.pump_timeout()
		}
		c.rx++
		result = c.h3.poll(c.buf[..n].clone(), time.sys_mono_now())!
	}
	return c.flush(result)
}

fn (mut c Client) pump_timeout() ![]quic.H3Event {
	result := c.h3.process_timeouts(time.sys_mono_now())!
	return c.flush(result)
}

fn (mut c Client) flush(result quic.H3PollResult) ![]quic.H3Event {
	c.next = result.next_timeout or { time.sys_mono_now() + 1_000_000_000 }
	for event in result.events {
		if event.kind in [.connection_error, .request_error, .goaway] {
			return error('hy2: HTTP/3 ${event.kind} ${event.error_code or { 0 }}')
		}
	}
	c.tx += result.outgoing.len
	for d in result.outgoing { c.udp.write(d.bytes)! }
	return result.events
}

pub fn connect(cfg Config) !&Client {
	return connect_budget(cfg, 5200)
}

fn connect_budget(cfg Config, budget u64) !&Client {
	if cfg.password == '' || cfg.password.len > 1024 || cfg.password.contains_any('\r\n') || cfg.server_name == '' || cfg.ca_pem == '' {
		return error('hy2: invalid configuration')
	}
	mut udp := net.dial_udp(cfg.server)!
	mut ready := false
	defer { if !ready { udp.close() or {} } }
	now := now_ms()
	mut qc, first := quic.dial(quic.DialParams{
		server_name:          cfg.server_name
		ca_bundle_pem:        cfg.ca_pem
		alpn_protocols:       ['h3']
		transport_parameters: quic.QuicTransportParameters{
			max_udp_payload_size:               u64(1200)
			max_idle_timeout:                   u64(30000)
			initial_max_data:                   u64(20971520)
			initial_max_stream_data_bidi_local: u64(8388608)
			initial_max_stream_data_uni:        u64(262144)
			initial_max_streams_uni:            u64(16)
			active_connection_id_limit:         u64(4)
		}
	}, time.sys_mono_now())!
	mut h := quic.new_h3_conn(mut qc, quic.H3ConnParams{})
	defer { if !ready { h.free() } }
	mut c := &Client{ udp: udp, conn: qc, h3: h, buf: []u8{len: 65535} }
	udp.write(first.bytes)!
	c.pump(0)!
	for !c.h3.established() {
		if c.conn.state() != .handshaking { return error('hy2: handshake closed') }
		if now_ms() >= now + 4500 || now_ms() >= now + budget {
			$if hy2_trace ? {
				eprintln('handshake rx=${c.rx} tx=${c.tx}')
			}
			return error('hy2: handshake timeout')
		}
		c.pump(150)!
	}
	id := c.h3.open_request_stream()!
	mut headers := []quic.QpackFieldLine{}
	for k, v in {
		':method':          'POST'
		':scheme':          'https'
		':authority':       'hysteria'
		':path':            '/auth'
		'hysteria-auth':    cfg.password
		'hysteria-cc-rx':   '0'
		'hysteria-padding': rand.bytes(128)!.hex()
	} {
		headers << quic.QpackFieldLine{ name: k, value: v, never_index: true }
	}
	c.h3.send_request_headers(id, headers, true)!
	c.pump(0)!
	for now_ms() < now + budget {
		if !c.h3.established() { return error('hy2: auth closed') }
		for event in c.pump(150)! {
			if event.kind == .response_headers && (event.stream_id or { continue }) == id {
				for field in event.headers {
					if field.name == ':status' {
						if field.value != '233' { return error('hy2: authentication rejected') }
						ready = true
						return c
					}
				}
			}
		}
	}
	return error('hy2: auth timeout')
}

fn request_frame(target string) ![]u8 {
	if target.len == 0 || target.len > 2048 || target.contains_any('\r\n\x00') {
		return error('invalid target')
	}
	mut req := quic.encode_varint(0x401)!
	req << quic.encode_varint(u64(target.len))!
	req << target.bytes()
	req << quic.encode_varint(0)!
	return req
}

// Return zero until the entire variable-length response header is available.
fn response_offset(reply []u8) !int {
	if reply.len < 3 { return 0 }
	if reply[0] != 0 { return error('hy2: destination unavailable') }
	n, k := quic.decode_varint(reply[1..]) or { return 0 }
	if n > 2048 { return error('hy2: invalid response') }
	offset := 1 + k + int(n)
	if reply.len <= offset { return 0 }
	pad, sz := quic.decode_varint(reply[offset..]) or { return 0 }
	if pad > 4096 { return error('hy2: excessive padding') }
	end := offset + sz + int(pad)
	return if reply.len >= end { end } else { 0 }
}

pub fn (mut c Client) open_tcp(target string) !u64 {
	stream := c.begin_tcp(target)!
	c.pump(0)!
	end := now_ms() + 3400
	mut reply := []u8{}
	for now_ms() < end {
		c.pump(100)!
		reply << c.conn.read_stream(stream)!
		offset := response_offset(reply)!
		if offset != 0 {
			c.pending = reply[offset..].clone()
			return stream
		}
	}
	return error('hy2: destination timeout')
}

fn (mut c Client) begin_tcp(target string) !u64 {
	req := request_frame(target)!
	stream := c.conn.open_stream(true)!
	c.conn.write_stream(stream, req, false)!
	return stream
}
