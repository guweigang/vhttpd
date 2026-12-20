module main

import time
import worker
import upstream.transport

fn main() {
	for size in [4, 32, 128] {
		for busy in [false, true] {
			mut state := &worker.WorkerState{}
			for i in 0 .. size {
				path := '/tmp/bench-${i}.sock'
				state.worker_backend.sockets << path
				state.worker_backend.managed_workers << transport.ManagedWorker{ socket_path: path, inflight_requests: if busy && i + 1 < size {
					i64(1)
				} else {
					i64(0)
				} }
			}
			mut runs := []i64{}
			for _ in 0 .. 4 {
				sw := time.new_stopwatch()
				for _ in 0 .. 5000 {
					path := state.lease_idle_socket() or { panic('missing lease') }
					if !state.request_released(path) { panic('missing release') }
				}
				runs << sw.elapsed().nanoseconds() / 5000
			}
			println('slots=${size} one_idle=${busy} ns/op=${runs}')
		}
	}
}
