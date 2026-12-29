module hy2

import net.http
import net
import time

fn test_tcp_frame() ! {
	assert request_frame('x:443')! == [u8(0x44), 1, 5, 120, 58, 52, 52, 51, 0]
	for value in ['', 'a'.repeat(2049), 'a\r\nb', 'a\x00'] {
		if _ := request_frame(value) {
			assert false
		}
	}
}

fn test_relay_destination_and_capability() ! {
	cfg := Router{}
	hosts := ['example.org']
	assert cfg.proxy_for('https://example.org.evil/', hosts)! == ''
	for invalid in ['http://example.org/', 'https://example.org:80/', 'https://guest@example.org/'] {
		if _ := cfg.proxy_for(invalid, hosts) {
			assert false
		}
	}
	url := cfg.proxy_for('https://example.org/test?email=a@b', hosts)!
	assert url.starts_with('http://v:')
	mut tcp := net.dial_tcp(url.all_after('@'))!
	defer { tcp.close() or {} }
	tcp.write_string('CONNECT example.org:443 HTTP/1.1\r\n\r\n')!
	mut buf := []u8{len: 128}
	n := tcp.read(mut buf) or { 0 }
	assert n == 0
	proxy := http.new_http_proxy(cfg.proxy_for('https://example.org/', hosts)!)!
	proxy.dial('example.org:443') or {
		assert err.msg().contains('502')
		return
	}
	assert false
}

fn test_interleaved_streams_keep_payload_and_lifecycle_independent() ! {
	mut a := Flow{ id: 4, job: Tunnel{ target: 'a:443' } }
	mut b := Flow{ id: 8, job: Tunnel{ target: 'b:443' } }
	a.deliver([u8(0), 1, 65, 2, 9])!
	assert !a.opened
	b.deliver([u8(0), 0, 0, 20, 21])!
	assert b.opened
	b_ready := <-b.job.ready
	assert b_ready == .ready
	b_payload := <-b.job.down
	assert b_payload == [u8(20), 21]
	b.end(.failed)
	a.deliver([u8(10), 11])!
	a_ready := <-a.job.ready
	assert a_ready == .ready
	a_payload := <-a.job.down
	assert a_payload == [u8(11)]
	a.deliver([u8(12)])!
	next_payload := <-a.job.down
	assert next_payload == [u8(12)]
	a.end(.retry)
	assert a.job.ready.len == 0
}

fn test_failed_stream_does_not_publish_success() {
	mut failed := Flow{ id: 4, job: Tunnel{} }
	failed.deliver([u8(1), 0, 0]) or {
		failed.end(.failed)
		status := <-failed.job.ready
		assert status == .failed
		return
	}
	assert false
}

fn test_router_ownership_is_per_snapshot() {
	a := Router{}
	copy := a
	b := Router{}
	assert a.owner.try_push(true) == .success
	assert copy.owner.try_push(true) == .not_ready
	assert b.owner.try_push(true) == .success
}

fn test_failed_connect_releases_all_waiters() {
	router := Router{}
	mut waiting := []Tunnel{}
	for _ in 0 .. 32 {
		job := Tunnel{ target: 'example.org:443' }
		accepted := router.submit(job)
		assert accepted
		waiting << job
	}
	for job in waiting {
		select {
			state := <-job.ready {
				assert state == .failed
			}
			2 * time.second {
				assert false
			}
		}
	}
}

fn test_response_rejects_oversize_and_waits_for_partial_varints() ! {
	for head in [[u8(0), 0x40, 0], [u8(0), 0, 0x40], [u8(0), 0, 2, 0]] {
		assert response_offset(head)! == 0
	}
	for head in [[u8(0), 0x48, 1], [u8(0), 0, 0x50, 1]] {
		if _ := response_offset(head) {
			assert false
		}
	}
}

fn test_wait_budget_rounds_up_and_bounds_dispatch_sleep() {
	assert wait_budget(100, 100, 10) == 1
	assert wait_budget(200, 100, 10) == 1
	assert wait_budget(0, 1000001, 10) == 2
	assert wait_budget(0, 1000000000, 10) == 10
}

fn test_bridge_drains_queued_bytes_before_closing() ! {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	defer { listener.close() or {} }
	mut peer := net.dial_tcp(listener.addr()!.str())!
	defer { peer.close() or {} }
	mut tcp := listener.accept()!
	defer { tcp.close() or {} }
	job := Tunnel{ tcp: tcp }
	job.down <- 'payload'.bytes()
	job.down.close()
	job.bridge(mut tcp)!
	mut buf := []u8{len: 256}
	mut received := []u8{}
	peer.set_read_timeout(time.second)
	for {
		n := peer.read(mut buf) or { break }
		if n == 0 { break }
		received << buf[..n]
	}
	assert received.bytestr() == 'HTTP/1.1 200 Connection Established\r\n\r\npayload'
}
