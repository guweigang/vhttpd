module worker

import time

// Owned by WorkerState.mu. Queue entries are hints: reservation, generation
// and drain state are always checked under the same lock before admission.
struct IdleSlots {
mut:
	by_path     map[string]int
	position    []int
	ring        []int
	queued      []bool
	head        int
	count       int
	check_after i64
	retry_at    i64
}

fn (mut ws WorkerState) prepare_idle_unlocked() {
	n := ws.worker_backend.managed_workers.len
	size := ws.worker_backend.sockets.len
	if ws.idle.position.len == n && ws.idle.ring.len == size { return }
	ws.idle = IdleSlots{
		position: []int{len: n, init: -1}
		queued:   []bool{len: n}
		ring:     []int{len: size}
	}
	for i, w in ws.worker_backend.managed_workers {
		ws.idle.by_path[w.socket_path] = i
		if w.proc == none && w.worker_cmd != '' {
			ws.idle.note_retry(w.next_retry_ts)
		}
	}
	for offset in 0 .. size {
		pos := (ws.worker_backend.rr_index + offset) % size
		idx := ws.idle.by_path[ws.worker_backend.sockets[pos]] or { continue }
		ws.idle.position[idx] = pos
		ws.return_idle_unlocked(idx)
	}
}

fn (mut idle IdleSlots) note_retry(at i64) {
	when := if at > 0 { at } else { i64(1) }
	if idle.retry_at == 0 || when < idle.retry_at { idle.retry_at = when }
}

fn (mut ws WorkerState) return_idle_unlocked(idx int) {
	if idx >= ws.idle.position.len || ws.idle.position[idx] < 0 || ws.idle.queued[idx] { return }
	w := ws.worker_backend.managed_workers[idx]
	if w.draining || w.inflight_requests > 0 || w.socket_path in ws.replacing { return }
	tail := (ws.idle.head + ws.idle.count) % ws.idle.ring.len
	ws.idle.ring[tail] = idx
	ws.idle.queued[idx] = true
	ws.idle.count++
}

fn (mut ws WorkerState) take_idle_unlocked() ?&RequestLease {
	for ws.idle.count > 0 {
		idx := ws.idle.ring[ws.idle.head]
		ws.idle.head = (ws.idle.head + 1) % ws.idle.ring.len
		ws.idle.count--
		ws.idle.queued[idx] = false
		mut w := ws.worker_backend.managed_workers[idx]
		if w.draining || w.inflight_requests > 0 || !ws.slot_available_unlocked(w.socket_path) {
			continue
		}
		if w.proc == none && ws.worker_backend.autostart && w.worker_cmd != '' {
			ws.idle.note_retry(w.next_retry_ts)
			continue
		}
		if w.process_exited() {
			ws.idle.note_retry(0)
			continue
		}
		w.inflight_requests++
		ws.worker_backend.managed_workers[idx] = w
		ws.worker_backend.rr_index = (ws.idle.position[idx] + 1) % ws.idle.ring.len
		return &RequestLease{ socket_path: w.socket_path, state: &ws, generation: ws.slot_generation_unlocked(w.socket_path) }
	}
	return none
}

// Reconcile busy processes on saturation, at most once per interval across
// all waiters. Failed starts also have a separate retry deadline under load.
fn (mut ws WorkerState) select_managed(port LifecyclePort) !&RequestLease {
	ws.mu.@lock()
	admission := ws.backend_admission_error_unlocked()
	if admission != '' {
		ws.mu.unlock()
		return error(admission)
	}
	ws.prepare_idle_unlocked()
	now := time.now().unix_milli()
	if ws.idle.retry_at == 0 || now < ws.idle.retry_at {
		if lease := ws.take_idle_unlocked() {
			ws.mu.unlock()
			return lease
		}
	}
	mono := time.sys_mono_now()
	if mono < ws.idle.check_after && (ws.idle.retry_at == 0 || now < ws.idle.retry_at) {
		ws.mu.unlock()
		return error('all workers busy')
	}
	ws.idle.check_after = mono + 250 * time.millisecond
	ws.idle.retry_at = 0
	mut draining := []SlotRestartCandidate{}
	for i, w in ws.worker_backend.managed_workers {
		if w.socket_path in ws.replacing { continue }
		if w.draining && w.inflight_requests == 0 {
			draining << SlotRestartCandidate{ idx: i, generation: ws.slot_generation_unlocked(w.socket_path) }
		}
		if w.next_retry_ts > now { ws.idle.note_retry(w.next_retry_ts) }
		ws.return_idle_unlocked(i)
	}
	ws.mu.unlock()
	ws.ensure_alive(port)
	for candidate in draining {
		ws.restart_slot_generation(port, candidate.idx, candidate.generation, 'drain_complete')
	}
	return ws.lease_idle_request() or {
		ws.mu.@lock()
		err_msg := ws.backend_admission_error_unlocked()
		ws.mu.unlock()
		return error(if err_msg != '' { err_msg } else { 'all workers busy' })
	}
}
