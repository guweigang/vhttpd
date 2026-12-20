module transport

import connection_runtime
import log
import os
import process_runtime
import time

pub struct ManagedWorker {
pub mut:
	id                int
	socket_path       string
	worker_cmd        string
	worker_env        map[string]string
	proc              ?&os.Process
	restart_count     int
	last_exit_ts      i64
	next_retry_ts     i64
	served_requests   i64
	inflight_requests i64
	draining          bool
}

pub struct WorkerSelectionDiagnostic {
pub:
	socket_path       string
	proc_alive        bool
	draining          bool
	inflight_requests i64
	probe_error       string
}

pub struct ManagedWorkerPool {}

pub fn ManagedWorker.wait_for_socket(socket_path string, timeout_ms int) ! {
	deadline := time.now().add(time.millisecond * timeout_ms)
	for time.now() < deadline {
		mut conn := connection_runtime.dial_unix_timeout(socket_path, deadline - time.now()) or {
			time.sleep(100 * time.millisecond)
			continue
		}
		conn.close() or {}
		return
	}
	return error('worker socket not ready: ${socket_path}')
}

// A connectable path can belong to another process. Managed startup publishes
// only a live registered child's socket (including children in its process group).
pub fn ManagedWorker.wait_for_process_socket(mut proc os.Process, socket_path string, timeout_ms int) ! {
	deadline := time.now().add(time.millisecond * timeout_ms)
	for time.now() < deadline {
		if !process_runtime.managed_process_alive(mut proc) {
			return error('worker exited before socket ready: ${socket_path}')
		}
		mut conn := connection_runtime.dial_unix_timeout(socket_path, deadline - time.now()) or {
			time.sleep(100 * time.millisecond)
			continue
		}
		owned := process_runtime.managed_process_owns_socket(proc, conn.sock.handle)
		conn.close() or {}
		if !owned { return error('worker socket ownership mismatch: ${socket_path}') }
		return
	}
	return error('worker socket not ready: ${socket_path}')
}

pub fn ManagedWorker.command_with_socket(worker_cmd string, worker_socket string, pool_size int) !string {
	if worker_cmd == '' {
		return error('empty worker command')
	}
	if worker_socket == '' {
		return error('worker socket is required when autostart is enabled')
	}
	if worker_cmd.contains('{socket}') {
		return worker_cmd.replace('{socket}', worker_socket)
	}
	if pool_size > 1 && worker_cmd.contains('--socket') {
		return error('worker-cmd for pool mode should omit --socket (auto-injected) or use {socket} placeholder')
	}
	if !worker_cmd.contains('--socket') {
		return '${worker_cmd} --socket ${worker_socket}'
	}
	return worker_cmd
}

pub fn ManagedWorker.merge_env(base map[string]string, extra map[string]string) map[string]string {
	mut merged := base.clone()
	for k, v in extra {
		merged[k] = v
	}
	return merged
}

pub fn ManagedWorker.launch_process(command string, environment map[string]string, workdir string) !&os.Process {
	return process_runtime.launch_managed_process(process_runtime.LaunchConfig{
		command:     command
		environment: environment
		workdir:     workdir
	})!
}

pub fn (mut w ManagedWorker) retire_process() bool {
	mut proc := w.proc or { return false }
	w.proc = none
	process_runtime.retire_managed_process(mut proc, false)
	return true
}

pub fn ManagedWorker.start(id int, worker_cmd string, worker_env map[string]string, worker_socket string, workdir string, pool_size int) !ManagedWorker {
	cmd := ManagedWorker.command_with_socket(worker_cmd, worker_socket, pool_size)!
	mut merged_env := ManagedWorker.merge_env(os.environ(), worker_env)
	merged_env['VHTTPD_PARENT_PID'] = '${os.getpid()}'
	redirect_cmd := if cmd.contains('vphp-worker') {
		'exec ${cmd} >> /tmp/vhttpd_php_worker_${id}.log 2>&1'
	} else if cmd.contains('php-cgi') {
		'exec ${cmd} >> /tmp/vhttpd_php_cgi_${id}.log 2>&1'
	} else {
		cmd
	}
	mut proc := ManagedWorker.launch_process(redirect_cmd, merged_env, workdir)!
	ManagedWorker.wait_for_process_socket(mut proc, worker_socket, 5000) or {
		process_runtime.retire_managed_process(mut proc, false)
		return err
	}
	return ManagedWorker{
		id:                id
		socket_path:       worker_socket
		worker_cmd:        cmd
		worker_env:        merged_env
		proc:              proc
		last_exit_ts:      0
		next_retry_ts:     0
		served_requests:   0
		inflight_requests: 0
		draining:          false
	}
}

pub fn ManagedWorker.build_slot(id int, worker_cmd string, worker_env map[string]string, worker_socket string, pool_size int) !ManagedWorker {
	cmd := ManagedWorker.command_with_socket(worker_cmd, worker_socket, pool_size)!
	mut merged_env := ManagedWorker.merge_env(os.environ(), worker_env)
	merged_env['VHTTPD_PARENT_PID'] = '${os.getpid()}'
	return ManagedWorker{
		id:                id
		socket_path:       worker_socket
		worker_cmd:        cmd
		worker_env:        merged_env
		last_exit_ts:      0
		next_retry_ts:     0
		served_requests:   0
		inflight_requests: 0
		draining:          false
	}
}

pub fn (mut w ManagedWorker) process_alive() bool {
	mut proc := w.proc or { return false }
	return process_runtime.managed_process_alive(mut proc)
}

pub fn (mut w ManagedWorker) process_exited() bool {
	mut proc := w.proc or { return false }
	return !process_runtime.managed_process_alive(mut proc)
}

pub fn (mut w ManagedWorker) stop() {
	mut proc := w.proc or { return }
	w.proc = none
	process_runtime.retire_managed_process(mut proc, true)
}

pub fn ManagedWorkerPool.stop(mut workers []ManagedWorker) {
	for i in 0 .. workers.len {
		workers[i].stop()
	}
}

pub fn ManagedWorkerPool.start(worker_cmd string, worker_env map[string]string, worker_sockets []string, workdir string) []ManagedWorker {
	if worker_sockets.len == 0 {
		return []ManagedWorker{}
	}
	mut workers := []ManagedWorker{}
	for i, socket_path in worker_sockets {
		mut slot := ManagedWorker.build_slot(i, worker_cmd, worker_env, socket_path,
			worker_sockets.len) or {
			log.error('worker slot init failed [${i}] ${socket_path}: ${err.msg()}')
			continue
		}
		worker := ManagedWorker.start(i, worker_cmd, worker_env, socket_path, workdir,
			worker_sockets.len) or {
			now := time.now().unix_milli()
			slot.restart_count = 1
			slot.last_exit_ts = now
			slot.next_retry_ts = now + 500
			workers << slot
			log.error('worker start failed [${i}] ${socket_path}: ${err.msg()}')
			continue
		}
		workers << worker
	}
	return workers
}

pub fn ManagedWorkerPool.restart_backoff_ms(restart_count int, base_ms int, max_ms int) int {
	mut delay := if base_ms > 0 { base_ms } else { 500 }
	mut step := if restart_count > 0 { restart_count - 1 } else { 0 }
	for step > 0 {
		delay *= 2
		if delay >= max_ms {
			return max_ms
		}
		step--
	}
	if delay > max_ms {
		return max_ms
	}
	return delay
}
