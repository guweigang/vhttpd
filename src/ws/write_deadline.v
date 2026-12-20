module ws

import connection_runtime
import time

// Only retain cancellation owners. A client descriptor can be closed and
// reused by another connection before a delayed timeout fires.
@[heap]
struct WriteTarget {
	owner    &IngressOwner @[required]
	serving  ?&IngressRun
	outbound ?&connection_runtime.Session
}

struct ActiveWrite {
	target   &WriteTarget @[required]
	deadline i64
}

fn (target &WriteTarget) interrupt() {
	if mut run := target.serving { run.request_stop() }
	if mut session := target.outbound { session.request_stop() }
}

fn (target &WriteTarget) begin() ?u64 {
	mut owner := target.owner
	owner.mu.@lock()
	if owner.closed {
		owner.mu.unlock()
		return none
	}
	owner.next++
	id := owner.next
	owner.writes[id] = ActiveWrite{ target: target, deadline: time.sys_mono_now() + owner.write_timeout }
	start := !owner.watching
	owner.watching = true
	owner.mu.unlock()
	if start { spawn owner.watch_writes() }
	return id
}

fn (target &WriteTarget) finish(id u64) bool {
	mut owner := target.owner
	owner.mu.@lock()
	defer { owner.mu.unlock() }
	entry := owner.writes[id] or { return false }
	owner.writes.delete(id)
	return !owner.closed && time.sys_mono_now() < entry.deadline
}

// One watchdog per active hub, including TLS and outbound sessions. Claim
// expired entries under mu; never hold the registry lock during shutdown.
fn (mut owner IngressOwner) watch_writes() {
	for {
		time.sleep(50 * time.millisecond)
		now := time.sys_mono_now()
		mut expired := []&WriteTarget{}
		owner.mu.@lock()
		if owner.writes.len == 0 && (owner.runs.len == 0 || owner.closed) {
			owner.watching = false
			owner.mu.unlock()
			return
		}
		for id, entry in owner.writes {
			if !owner.closed && now < entry.deadline { continue }
			expired << entry.target
			owner.writes.delete(id)
		}
		owner.mu.unlock()
		for target in expired { target.interrupt() }
	}
}
