module hy2

import crypto.rand
import encoding.base64
import net
import net.urllib
import time
import io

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
	// A failed route can be retried only before handing the tunnel to TLS.
	for _ in 0 .. 2 {
		mut client := cfg.acquire() or {
			if err.msg() in ['hy2: handshake timeout', 'hy2: auth timeout'] {
				eprintln(err.msg())
				continue
			}
			eprintln('hy2: connection failed')
			break
		}
		stream := client.open_tcp(addr) or {
			client.close()
			eprintln('hy2: TCP open failed')
			if err.msg() == 'hy2: destination timeout' { continue }
			break
		}

		tcp.write_string('HTTP/1.1 200 Connection Established\r\n\r\n') or {
			client.close()
			return
		}
		client.bridge(mut tcp, stream) or {
			$if hy2_trace ? {
				eprintln('bridge rx=${client.rx} tx=${client.tx} uses=${client.uses} code=${err.code()}')
			}
			client.close()
			return
		}
		cfg.recycle(mut client)
		return
	}
	tcp.write_string('HTTP/1.1 502 Bad Gateway\r\n\r\n') or {}
}

fn (mut c Client) bridge(mut tcp net.TcpConn, stream u64) ! {
	mut buf := []u8{len: 16384}
	tcp.set_read_timeout(2 * time.millisecond)
	end := now_ms() + 25000
	if c.pending.len > 0 { tcp.write(c.pending)! }
	for now_ms() < end {
		n := tcp.read(mut buf) or {
			if err is io.Eof {
				$if hy2_trace ? {
					eprintln('local EOF')
				}
				return c.finish_stream(stream)
			}
			if err.code() != net.err_timed_out_code { return err }
			0
		}
		if n > 0 {
			$if hy2_trace ? {
				eprintln('up ${n} ms=${now_ms() + 25000 - end}')
			}
			c.conn.write_stream(stream, buf[..n], false)!
			c.pump(0)!
		}
		c.pump(3)!
		data := c.conn.read_stream(stream)!
		if data.len > 0 {
			$if hy2_trace ? {
				eprintln('down ${data.len} ms=${now_ms() + 25000 - end}')
			}
			tcp.write(data)!
		}
		if status := c.conn.stream_recv_status(stream) {
			// A FIN may precede missing data. Let TLS consume close_notify.
			if status.state == .reset_received { return error('stream reset') }
		}
	}
	$if hy2_trace ? {
		eprintln('deadline')
	}
	return error('hy2: relay deadline exceeded')
}

// A router belongs to one trusted runtime and one immutable upstream.
// An unbuffered handoff keeps one owner per QUIC connection, even when
// multiple JS fetches overlap. Unclaimed connections expire independently.
pub struct Router {
pub:
	config Config
	idle   chan &Client = chan &Client{}
}

fn (r Router) acquire() !&Client {
	select {
		c := <-r.idle {
			$if hy2_trace ? {
				eprintln('reusing')
			}
			return c
		}
		25 * time.millisecond {
		}
	}
	return connect(r.config)
}

fn (r Router) recycle(mut c Client) {
	c.uses++
	until := now_ms() + 8000
	for c.uses < 8 && now_ms() < until {
		c.pump(5) or { break }
		select {
			r.idle <- c {
				return
			}
			40 * time.millisecond {
			}
		}
	}
	c.close()
}

// A remote STOP_SENDING may precede local EOF after the TLS response.
fn (mut c Client) finish_stream(stream u64) ! {
	c.conn.write_stream(stream, [], true) or {
		if !err.msg().contains('send side already closed') { return err }
	}
	c.pump(0)!
}
