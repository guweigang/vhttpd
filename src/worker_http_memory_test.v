module main

import executor
import net.http
import os
import time
import worker

fn worker_http_memory_batch(mut app App, count int) {
	mut facade := app.as_facade()
	selection := app.engines.dispatch_selection('')
	for _ in 0 .. count {
		outcome := selection.dispatch_http(mut facade, executor.HttpLogicDispatchRequest{
			method: 'GET'
			path:   '/memory'
			req:    http.Request{ method: .get, url: '/memory' }
		}) or { panic(err) }
		assert outcome.response.status == 200
		assert outcome.response.body == 'ok'
	}
}

fn worker_stream_memory_batch(mut app App, count int) {
	for _ in 0 .. count {
		runtime := app.build_stream_runtime_context()
		response := runtime.dispatch_open('GET', '/memory', '', '', 'memory', 'trace', {}, {}) or { panic(err) }
		assert response.done
		assert response.error == ''
	}
}

fn assert_worker_request_memory_reclaimed(stream bool) {
	assert gc_is_enabled()
	root := os.join_path(os.temp_dir(), 'worker-http-memory-${os.getpid()}-${time.sys_mono_now()}')
	os.mkdir_all(root) or { panic(err) }
	defer { os.rmdir_all(root) or {} }
	path := os.join_path(root, 'worker.sock')
	script := os.join_path(root, 'worker.py')
	os.write_file(script, 'import socket,struct,sys,json
s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(64)
def read(c,n):
 b=b""
 while len(b)<n:
  v=c.recv(n-len(b))
  if not v: raise EOFError()
  b+=v
 return b
while True:
 c,_=s.accept()
 try:
  n=struct.unpack("!I",read(c,4))[0]; read(c,n)
  b=json.dumps(dict(status=200,body="ok",done=True)).encode()
  c.sendall(struct.pack("!I",len(b))+b)
 except (EOFError,BrokenPipeError): pass
 finally: c.close()
') or { panic(err) }
	python := os.find_abs_path_of_executable('python3') or { panic(err) }
	mut peer := os.new_process(python)
	peer.set_args([script, path])
	peer.run()
	defer {
		if peer.is_alive() { peer.signal_kill() }
		peer.wait()
		peer.close()
	}
	deadline := time.now().add(5 * time.second)
	for !os.exists(path) {
		assert peer.is_alive()
		assert time.now() < deadline
		time.sleep(time.millisecond)
	}
	state := &worker.WorkerState{
		worker_backend: worker.WorkerBackendRuntime{
			sockets:         [path]
			read_timeout_ms: 2000
		}
	}
	mut app := &App{ engines: EngineRuntime{ primary: state } }
	batch := if stream { worker_stream_memory_batch } else { worker_http_memory_batch }
	batch(mut app, 512)
	gc_collect()
	before := gc_memory_use()
	batch(mut app, 8192)
	gc_collect()
	after := gc_memory_use()
	println('WORKER_MEMORY stream=${stream} before=${before} after=${after} requests=8192')
	assert after <= before + 2 * 1024 * 1024, 'completed Worker HTTP requests retained memory: ${before} -> ${after}'
}

fn test_completed_worker_http_requests_release_native_request_hosts() {
	assert_worker_request_memory_reclaimed(false)
}

fn test_completed_worker_stream_requests_release_native_request_hosts() {
	assert_worker_request_memory_reclaimed(true)
}
