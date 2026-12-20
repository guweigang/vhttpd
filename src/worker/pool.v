module worker

import connection_runtime

fn (mut ws WorkerState) index_by_socket_unlocked(socket_path string) int {
	ws.prepare_idle_unlocked()
	return ws.idle.by_path[socket_path] or { -1 }
}

pub fn (mut ws WorkerState) next_socket() ?string {
	ws.mu.@lock()
	defer {
		ws.mu.unlock()
	}
	if ws.backend_admission_error_unlocked() != '' || ws.worker_backend.sockets.len == 0 {
		return none
	}
	idx := ws.worker_backend.rr_index % ws.worker_backend.sockets.len
	socket_path := ws.worker_backend.sockets[idx]
	ws.worker_backend.rr_index = (idx + 1) % ws.worker_backend.sockets.len
	return socket_path
}

pub fn (mut ws WorkerState) lease_idle_socket() ?string {
	lease := ws.lease_idle_request() or { return none }
	return lease.socket_path
}

fn (mut ws WorkerState) lease_idle_request() ?&RequestLease {
	ws.mu.@lock()
	defer {
		ws.mu.unlock()
	}
	if ws.backend_admission_error_unlocked() != '' || ws.worker_backend.sockets.len == 0 {
		return none
	}
	ws.prepare_idle_unlocked()
	return ws.take_idle_unlocked()
}

fn (mut ws WorkerState) select_socket_core(port LifecyclePort, kind string) !string {
	lease := ws.select_request_core(port, kind)!
	return lease.socket_path
}

struct SlotRestartCandidate {
	idx        int
	generation &SlotGeneration @[required]
}

fn (mut ws WorkerState) select_request_core(port LifecyclePort, kind string) !&RequestLease {
	ws.mu.@lock()
	admission_error := ws.backend_admission_error_unlocked()
	if admission_error != '' {
		ws.mu.unlock()
		return error(admission_error)
	}
	socket_len := ws.worker_backend.sockets.len
	autostart := ws.worker_backend.autostart
	managed_worker_len := ws.worker_backend.managed_workers.len
	ws.mu.unlock()
	if socket_len == 0 {
		return error('worker not configured for kind: ${kind}')
	}
	mut last_err := 'worker unavailable'
	if autostart && managed_worker_len > 0 {
		return ws.select_managed(port)
	}
	for _ in 0 .. socket_len {
		socket_path := ws.next_socket() or { break }
		mut probe_conn := connection_runtime.dial_unix(socket_path) or {
			last_err = err.msg()
			continue
		}
		probe_conn.close() or {}
		return ws.unmanaged_request_lease(socket_path)
	}
	return error(last_err)
}

pub fn (mut ws WorkerState) select_socket(port LifecyclePort, kind string) !string {
	socket_path := ws.select_socket_core(port, kind) or {
		ws.emit_selection_failure(port, kind, err.msg())
		return err
	}
	return socket_path
}

fn (mut ws WorkerState) unmanaged_request_lease(path string) !&RequestLease {
	ws.mu.@lock()
	defer { ws.mu.unlock() }
	admission := ws.backend_admission_error_unlocked()
	if admission != '' { return error(admission) }
	return &RequestLease{ socket_path: path, state: &ws, generation: ws.slot_generation_unlocked(path) }
}
