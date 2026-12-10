module host

import net
import os
import time

fn local_worker_fixture(root string, name string) !(Project, string) {
	dir := os.join_path(root, name)
	os.mkdir(dir)!
	mut reservation := net.listen_tcp(.ip, '127.0.0.1:0')!
	port := reservation.addr()!.port()!
	reservation.close()!
	path := os.join_path(dir, 'vhttpd.toml')
	os.write_file(path, 'version=2\n[control]\nlistener="listener:admin"\ntoken="fixture-token"\n[listeners.admin]\nprotocol="http"\nhost="127.0.0.1"\nport=${port}\n')!
	binary := os.join_path(dir, 'fake-vhttpd')
	os.write_file(binary, '#!/usr/bin/env python3\nfrom http.server import BaseHTTPRequestHandler, HTTPServer\nclass Handler(BaseHTTPRequestHandler):\n def do_GET(self):\n  self.send_response(200); self.end_headers(); self.wfile.write(b"{}")\n def log_message(self,*args): pass\nprint("fixture ${name}", flush=True)\nHTTPServer(("127.0.0.1",${port}),Handler).serve_forever()\n')!
	os.chmod(binary, 0o755)!
	return project_from_file(path, dir)!, binary
}

fn local_worker_snapshot(worker Worker, sequence u64, phase Phase) !Snapshot {
	deadline := time.ticks() + 12000
	mut last := Snapshot{}
	for time.ticks() < deadline {
		select {
			snapshot := <-worker.snapshots {
				last = snapshot
				if snapshot.sequence == sequence && snapshot.phase == phase { return snapshot }
			}
			80 * time.millisecond {}
		}
	}
	return error('sequence ${sequence}, expected ${phase}, got ${last.phase}: ${last.message}\n${last.logs}')
}

fn test_worker_switches_and_stops_local_environments_independently() ! {
	$if !windows {
		root := os.join_path(os.temp_dir(), 'workbench-multi-runtime-${os.getpid()}')
		os.mkdir(root)!
		defer { os.rmdir_all(root) or {} }
		old_data := os.getenv_opt('VHTTPD_DESKTOP_DATA_DIR')
		os.setenv('VHTTPD_DESKTOP_DATA_DIR', root, true)
		defer {
			if value := old_data { os.setenv('VHTTPD_DESKTOP_DATA_DIR', value, true) }
			else { os.unsetenv('VHTTPD_DESKTOP_DATA_DIR') }
		}
		first, first_binary := local_worker_fixture(root, 'first')!
		worker := new_worker()
		mut shutdown := false
		defer {
			if !shutdown {
				worker.commands <- Command{action: .shutdown}
				_ := <-worker.done
			}
		}

		worker.commands <- Command{sequence: 1, action: .start, project: first, binary: first_binary}
		first_started := local_worker_snapshot(worker, 1, .running)!
		second, second_binary := local_worker_fixture(root, 'second')!
		worker.commands <- Command{sequence: 2, action: .select_project, project: second}
		second_selected := local_worker_snapshot(worker, 2, .stopped)!
		assert second_selected.project == second.config_path
		assert second_selected.local_processes[first.config_path] == .running
		assert admin_ready(first_started.admin_url, first_started.token)

		worker.commands <- Command{sequence: 3, action: .start, project: second, binary: second_binary}
		second_started := local_worker_snapshot(worker, 3, .running)!
		assert second_started.local_processes.len == 2
		assert second_started.pid != first_started.pid

		worker.commands <- Command{sequence: 4, action: .select_project, project: first}
		first_returned := local_worker_snapshot(worker, 4, .running)!
		assert first_returned.pid == first_started.pid
		assert first_returned.logs.contains('fixture first')
		assert !first_returned.logs.contains('fixture second')
		worker.commands <- Command{sequence: 5, action: .stop}
		first_stopped := local_worker_snapshot(worker, 5, .stopped)!
		assert first.config_path !in first_stopped.local_processes
		assert first_stopped.local_processes[second.config_path] == .running
		assert admin_ready(second_started.admin_url, second_started.token)

		worker.commands <- Command{action: .shutdown}
		_ := <-worker.done
		shutdown = true
		assert !admin_ready(second_started.admin_url, second_started.token)
	}
}
