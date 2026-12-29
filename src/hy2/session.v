module hy2

import socket_runtime
import time

// Only the session owner accesses QUIC, including timers and HTTP/3 control
// streams. TCP writes remain isolated behind bounded queues.
struct Flow {
	id  u64
	job Tunnel
mut:
	header   []u8
	opened   bool
	blocked  bool
	deadline u64
}

fn (mut f Flow) deliver(data []u8) ! {
	if data.len == 0 { return }
	if !f.opened {
		f.header << data
		offset := response_offset(f.header)!
		if offset == 0 { return }
		f.opened = true
		f.deadline = now_ms() + 25000
		f.job.ready <- OpenResult.ready
		if f.header.len > offset { f.job.down <- f.header[offset..].clone() }
		f.header = []u8{}
	} else {
		f.job.down <- data
	}
}

fn (f Flow) end(reason OpenResult) {
	if !f.opened { f.job.ready <- reason }
	f.job.down.close()
}

fn (mut c Client) receive(mut f Flow) ! {
	if status := c.conn.stream_recv_status(f.id) {
		if status.state == .reset_received { return error('hy2: stream reset') }
	}
	f.blocked = f.job.down.len == f.job.down.cap
	if !f.blocked { f.deliver(c.conn.read_stream(f.id)!)! }
}

fn (mut c Client) dispatch(first Tunnel, jobs chan Tunnel) ! {
	mut flows := []Flow{cap: 32}
	defer {
		for f in flows { f.end(.retry) }
	}
	mut idle := now_ms()
	mut opened := 0
	mut initial := true
	mut fds := []int{cap: 33}
	mut buf := []u8{len: 16384}
	mut dirty := false
	for initial || c.conn.state() == .established {
		// Bound retained QUIC stream state. Drain live streams before rotation.
		for (initial || jobs.len > 0) && flows.len < 32 && opened < 128 {
			job := if initial { first } else { <-jobs }
			initial = false
			id := c.begin_tcp(job.target) or {
				job.ready <- OpenResult.retry
				opened = 128
				break
			}
			window := if job.retry { u64(3400) } else { u64(1800) }
			flows << Flow{ id: id, job: job, deadline: now_ms() + window }
			opened++
			c.pump(0)!
		}
		// Flush pending FINs before waiting for more data.
		if dirty {
			c.pump(0)!
			dirty = false
		}
		if flows.len == 0 && (opened >= 128 || now_ms() - idle >= 8000) { return }
		fds.clear()
		fds << c.udp.sock.handle
		mut readers := [32]int{}
		for i, f in flows {
			if f.opened {
				if tcp := f.job.tcp {
					readers[i] = fds.len
					fds << tcp.sock.handle
				}
			}
		}
		// The short ceiling bounds admission latency for a newly queued job.
		wait := wait_budget(time.sys_mono_now(), c.next, if flows.len > 0 { 4 } else { 10 })
		mask := socket_runtime.wait_readable(fds, wait)!
		got_packet := mask & 1 != 0
		if got_packet { c.pump(1)! }
		if time.sys_mono_now() >= c.next { c.pump_timeout()! }
		now := now_ms()
		if flows.len > 0 { idle = now }
		for i := flows.len - 1; i >= 0; i-- {
			expired := now >= flows[i].deadline
			mut done := expired
			if !done && (got_packet || flows[i].blocked) {
				c.receive(mut flows[i]) or { done = true }
			}
			if !done && readers[i] > 0 && mask & (u64(1) << readers[i]) != 0 {
				if tcp := flows[i].job.tcp {
					n := tcp.read(mut buf) or { 0 }
					if n > 0 {
						c.conn.write_stream(flows[i].id, buf[..n], false) or { done = true }
						c.pump(0)!
					} else {
						done = true
					}
				}
			}
			if !done { continue }
			// Avoid retrying on a stalled connection, but never cancel siblings.
			if expired && !flows[i].opened && flows.len == 1 { opened = 128 }
			flows[i].end(if expired { OpenResult.retry } else { OpenResult.failed })
			c.conn.write_stream(flows[i].id, [], true) or {}
			dirty = true
			flows.delete(i)
		}
	}
}
