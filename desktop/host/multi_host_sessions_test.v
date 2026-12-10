module host

import os
import time

fn wait_for_host_sessions(worker ServerWorker, connected []string, disconnected []string) !map[string]ServerSnapshot {
	deadline := time.ticks() + 6000
	mut last := map[string]ServerSnapshot{}
	for time.ticks() < deadline {
		select {
			update := <-worker.snapshots {
				states := update.sessions
				last = states.clone()
				if connected.all(states[it].connected)
					&& disconnected.all(states[it].server_id == it && !states[it].connected) {
					return states
				}
			}
			100 * time.millisecond {}
		}
	}
	return error('Timed out waiting for host sessions: connected=${connected}, disconnected=${disconnected}, status=${last.values().map(it.message)}')
}

fn test_server_worker_keeps_independent_ssh_masters() ! {
	$if !windows {
		fixture := os.join_path(os.temp_dir(), 'workbench-host-pool-' + new_remote_id()!)
		os.mkdir(fixture)!
		defer { os.rmdir_all(fixture) or {} }
		fake_ssh := os.join_path(fixture, 'ssh')
		// Simulate the control path becoming ready. No remote network is used.
		os.write_file(fake_ssh, '#!/bin/sh\n' +
			'if [ "$1" = "-N" ]; then\n' +
			'  /usr/bin/touch "$5" || exit 1\n' +
			'  exec /bin/sleep 30\n' +
			'fi\n' +
			'/bin/cat >/dev/null\n' +
			'exit 1\n')!
		os.chmod(fake_ssh, 0o700)!
		worker := ServerWorker{}
		spawn server_supervise(worker, fake_ssh)
		defer {
			worker.commands <- ServerCommand{action: .shutdown}
			_ := <-worker.done
		}
		first := RemoteServer{id: 'ab'.repeat(12), name: 'first', ssh_host: '127.0.0.1', ssh_port: 2201}
		second := RemoteServer{id: 'cd'.repeat(12), name: 'second', ssh_host: '127.0.0.1', ssh_port: 2202}
		worker.commands <- ServerCommand{action: .connect, server: first, sequence: 1}
		initial := wait_for_host_sessions(worker, [first.id], [])!
		first_path := initial[first.id].control_path
		assert first_path != '' && os.exists(first_path)

		worker.commands <- ServerCommand{action: .connect, server: second, sequence: 2}
		both := wait_for_host_sessions(worker, [first.id, second.id], [])!
		second_path := both[second.id].control_path
		assert second_path != '' && second_path != first_path && os.exists(second_path)
		assert both[first.id].control_path == first_path && os.exists(first_path)

		worker.commands <- ServerCommand{action: .disconnect, server: second, sequence: 3}
		retained := wait_for_host_sessions(worker, [first.id], [second.id])!
		assert retained[first.id].control_path == first_path && os.exists(first_path)
		assert retained[first.id].sequence == 1 && retained[second.id].sequence == 3
		assert !os.exists(second_path)
	}
}
