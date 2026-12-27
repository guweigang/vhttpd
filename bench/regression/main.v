module main

import executor
import net.http
import os
import upstream.transport
import worker

fn main() {
	match os.args[1] {
		'lease_idle', 'lease_busy' {
			busy := os.args[1] == 'lease_busy'
			mut state := &worker.WorkerState{}
			for i in 0 .. 128 {
				path := '/tmp/bench-${i}.sock'
				state.worker_backend.sockets << path
				state.worker_backend.managed_workers << transport.ManagedWorker{
					socket_path:       path
					inflight_requests: if busy && i < 127 { i64(1) } else { i64(0) }
				}
			}
			measure(30000, fn [busy, mut state] (_ int) ! {
				path := state.lease_idle_socket() or { return error('missing lease') }
				if busy && path != '/tmp/bench-127.sock' { return error('leased busy socket') }
				if !state.request_released(path) { return error('release failed') }
			})!
		}
		'dispatch' {
			root := os.getwd()
			entry := os.join_path(root, 'handler.js')
			exec := executor.new_inproc_vjsx_executor(executor.VjsxRuntimeFacadeConfig{
				thread_count:    1
				app_entry:       entry
				module_root:     root
				runtime_profile: 'script'
			})
			defer { exec.close() }
			mut host := executor.NoOpAppFacade{}
			measure(1000, fn [exec, mut host] (i int) ! {
				result := exec.dispatch_http_with_host(mut host, executor.HttpLogicDispatchRequest{
					method:     'GET'
					path:       '/'
					request_id: i.str()
					req:        http.Request{ method: .get, url: '/', host: 'test.local' }
				})!
				if result.response.status != 200 || result.response.body != 'ok' {
					return error('incorrect dispatch response')
				}
			})!
		}
		else { panic('unknown scenario') }
	}
}
