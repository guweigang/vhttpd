module hy2

import crypto.rand
import encoding.base64
import net
import net.urllib
import time

// Only the caller holding the ephemeral CONNECT capability can use this
// single-request relay. The destination is fixed before the listener opens.
pub fn (cfg Router) proxy_for(url string, hosts []string) !string {
	target := urllib.parse(url)!
	if target.hostname().to_lower() !in hosts { return '' }
	if target.scheme != 'https' || target.port() !in ['', '443'] || url.all_after('://').all_before('/').all_before('?').all_before('#').contains('@') {
		return error('hy2: HTTPS on port 443 required')
	}
	addr := target.hostname() + ':443'
	secret := rand.bytes(24)!.hex()
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	local := listener.addr() or {
		listener.close() or {}
		return err
	}
	spawn serve_one(mut listener, cfg, addr, secret)
	return 'http://v:${secret}@${local}'
}

fn serve_one(mut listener net.TcpListener, cfg Router, addr string, secret string) {
	listener.set_accept_timeout(5 * time.second)
	mut tcp := listener.accept() or {
		listener.close() or {}
		return
	}
	listener.close() or {}
	defer { tcp.close() or {} }
	tcp.set_read_timeout(2 * time.second)
	tcp.set_write_timeout(3 * time.second)
	mut head := []u8{cap: 4096}
	mut buf := []u8{len: 512}
	for head.len < 4096 {
		n := tcp.read(mut buf) or { return }
		if n == 0 { return }
		head << buf[..n]
		if head.len >= 4 && head[head.len - 4..] == [u8(13), 10, 13, 10] { break }
	}
	auth := base64.encode(('v:' + secret).bytes())
	request := head.bytestr()
	if !request.starts_with('CONNECT ' + addr + ' HTTP/1.') || !request.contains('\r\nProxy-Authorization: Basic ' + auth + '\r\n') || !request.ends_with('\r\n\r\n') {
		return
	}
	// Never replay application bytes. Only a failed pre-CONNECT attempt can retry.
	tcp.set_read_timeout(2 * time.millisecond)
	for attempt in 0 .. 2 {
		job := Tunnel{ target: addr, tcp: tcp, retry: attempt > 0 }
		if !cfg.submit(job) { break }
		result := <-job.ready
		if result == .retry { continue }
		if result == .failed { break }
		job.bridge(mut tcp) or {}
		return
	}
	tcp.write_string('HTTP/1.1 502 Bad Gateway\r\n\r\n') or {}
}

// Router copies in a single immutable egress snapshot share these channels.
// A new snapshot has new channels, including when credentials rotate.
pub struct Router {
	jobs  chan Tunnel = chan Tunnel{cap: 64}
	owner chan bool   = chan bool{cap: 1}
pub:
	config Config
}

enum OpenResult {
	failed
	retry
	ready
}

struct Tunnel {
	target string
	retry  bool
	ready  chan OpenResult = chan OpenResult{cap: 1}
	tcp    ?&net.TcpConn
	down   chan []u8 = chan []u8{cap: 32}
}

fn (r Router) submit(job Tunnel) bool {
	if r.jobs.try_push(job) != .success { return false }
	r.start_if_needed()
	return true
}

fn (r Router) start_if_needed() {
	if r.owner.try_push(true) == .success {
		spawn r.run()
	}
}

fn (r Router) run() {
	defer {
		_ := <-r.owner
		// A submitter may have seen the previous owner just before it exited.
		if r.jobs.len > 0 { r.start_if_needed() }
	}
	// Only the owner dequeues. A previous owner may already have consumed
	// the initiating job by the time this worker wins the token.
	if r.jobs.len == 0 { return }
	first := <-r.jobs
	// Reserve the full original handshake window for the last attempt.
	budget := if first.retry { u64(5200) } else { u64(2200) }
	mut client := connect_budget(r.config, budget) or {
		retry := err.msg() in ['hy2: handshake timeout', 'hy2: auth timeout']
		n := r.jobs.len
		first.ready <- if retry { OpenResult.retry } else { OpenResult.failed }
		for _ in 0 .. n {
			job := <-r.jobs
			job.ready <- if retry { OpenResult.retry } else { OpenResult.failed }
		}
		return
	}
	defer { client.close() }
	client.dispatch(first, r.jobs) or { return }
}

// The owner borrows the read side until it closes down. Even on write
// failure wait for that handoff before serve_one releases the descriptor.
fn (job Tunnel) bridge(mut tcp net.TcpConn) ! {
	defer {
		net.shutdown(tcp.sock.handle)
		for {
			_ := <-job.down or { break }
		}
	}
	tcp.write_string('HTTP/1.1 200 Connection Established\r\n\r\n')!
	for {
		data := <-job.down or { return }
		tcp.write(data)!
	}
}
