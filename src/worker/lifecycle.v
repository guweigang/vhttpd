module worker

import time
import upstream.transport

pub fn (mut ws WorkerState) ensure_slot(port LifecyclePort, idx int) {
	ws.replace_slot(port, idx, none, '', false)
}

pub fn (mut ws WorkerState) restart_slot(port LifecyclePort, idx int, reason string) {
	ws.restart_slot_generation(port, idx, none, reason)
}

fn (mut ws WorkerState) restart_slot_generation(port LifecyclePort, idx int, expected ?&SlotGeneration, reason string) {
	ws.replace_slot(port, idx, expected, reason, true)
}

// Reserve one slot under the pool lock. The old generation owns any dial in
// progress; no other slot should wait for its fence, process or readiness.
fn (mut ws WorkerState) replace_slot(port LifecyclePort, idx int, expected ?&SlotGeneration, reason string, force bool) {
	ws.mu.@lock()
	if ws.backend_admission_error_unlocked() != '' || !ws.worker_backend.autostart
		|| idx < 0 || idx >= ws.worker_backend.managed_workers.len {
		ws.mu.unlock()
		return
	}
	mut w := ws.worker_backend.managed_workers[idx]
	path := w.socket_path
	if active := ws.replacing[path] {
		ws.mu.unlock()
		// Administrative restart is synchronous. Selection and drain scans
		// must be able to move on to other slots immediately.
		if force && expected == none { _ := <-active }
		return
	}
	if !force && (w.process_alive() || w.next_retry_ts > time.now().unix_milli()) {
		ws.mu.unlock()
		return
	}
	mut old := ws.slot_generation_unlocked(path)
	if token := expected {
		// Completion and scheduler scans release mu before restarting. A
		// resume can admit new work without changing the generation.
		if voidptr(token) != voidptr(old) || !w.draining || w.inflight_requests != 0 {
			ws.mu.unlock()
			return
		}
	}
	done := chan bool{}
	ws.replacing[path] = done
	ws.slot_generations[path] = &SlotGeneration{ retired: true }
	workdir := ws.worker_backend.workdir
	delay_ms := transport.ManagedWorkerPool.restart_backoff_ms(w.restart_count,
		ws.worker_backend.restart_backoff_ms, ws.worker_backend.restart_backoff_max_ms)
	// Transfer the process to this operation. A drain requested during startup
	// belongs to the replacement and is preserved when publishing below.
	ws.worker_backend.managed_workers[idx] = transport.ManagedWorker{
		...w
		proc: none
		inflight_requests: 0
		served_requests: 0
		draining: false
	}
	ws.mu.unlock()

	old.retire()
	restarted := w.retire_process()
	mut failure := ''
	launch_slot(mut w, workdir) or { failure = err.msg() }
	w.restart_count++
	w.last_exit_ts = time.now().unix_milli()
	w.next_retry_ts = if failure == '' { i64(0) } else { w.last_exit_ts + delay_ms }
	w.inflight_requests = 0
	w.served_requests = 0

	// Backend start/stop join this reservation before taking the handles.
	// Signal completion before emitting events: callbacks may stop the pool.
	ws.mu.@lock()
	w.draining = ws.worker_backend.managed_workers[idx].draining
	ws.worker_backend.managed_workers[idx] = w
	admitted := ws.backend_admission_error_unlocked() == ''
	if ws.backend_stop == none && failure == '' { ws.publish_slot_generation_unlocked(path) }
	ws.replacing.delete(path)
	if failure == '' {
		ws.return_idle_unlocked(idx)
	} else {
		ws.idle.note_retry(w.next_retry_ts)
	}
	done.close()
	ws.mu.unlock()
	if !admitted { return }
	mut fields := {
		'worker_id':     '${w.id}'
		'socket':        path
		'restart_count': '${w.restart_count}'
	}
	if failure != '' {
		fields['next_retry_ts'] = '${w.next_retry_ts}'
		fields['reason'] = if reason != '' { '${reason}; ${failure}' } else { failure }
		port.emit('worker.restart_scheduled', fields)
		return
	}
	if ws.avail_ch.cap > 0 {
		select {
			ws.avail_ch <- true {}
			else {}
		}
	}
	if force && restarted {
		fields['reason'] = reason
		port.emit('worker.restarted', fields)
	} else {
		port.emit('worker.started', fields)
	}
}

fn launch_slot(mut w transport.ManagedWorker, workdir string) ! {
	cmd_str := if w.worker_cmd.starts_with('exec ') { w.worker_cmd } else { 'exec ' + w.worker_cmd }
	redirect_cmd := if w.worker_cmd.contains('vphp-worker') {
		'${cmd_str} >> /tmp/vhttpd_php_worker_${w.id}.log 2>&1'
	} else {
		cmd_str
	}
	mut proc := transport.ManagedWorker.launch_process(redirect_cmd, w.worker_env, workdir)!
	w.proc = proc
	transport.ManagedWorker.wait_for_process_socket(mut proc, w.socket_path, 1500) or {
		w.retire_process()
		return err
	}
}

pub fn (mut ws WorkerState) ensure_alive(port LifecyclePort) {
	ws.mu.@lock()
	count := if ws.backend_admission_error_unlocked() == '' && ws.worker_backend.autostart {
		ws.worker_backend.managed_workers.len
	} else {
		0
	}
	ws.mu.unlock()
	for i in 0 .. count { ws.ensure_slot(port, i) }
}
