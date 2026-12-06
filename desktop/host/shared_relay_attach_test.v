module host

import config
import os

fn test_attach_saved_relay_persists_from_stopped_environment_and_refuses_conflicts() ! {
	dir := os.join_path(os.real_path(os.temp_dir()), 'attach-relay-' + new_remote_id()!)
	os.mkdir(dir)!
	defer { os.rmdir_all(dir) or {} }
	project := create_project(CreateProjectOptions{ name: 'fixture', parent_dir: dir, template: 'environment' })!
	original := os.read_file(project.config_path)!
	include := os.join_path(project.workdir, 'relay-include.toml')
	include_text := '# Existing include\n'
	os.write_file(include, include_text)!
	os.write_file(project.config_path, original.replace('include = []', 'include = ["relay-include.toml"]'))!
	mut manager := new_manager()
	manager.select_project(project)!
	relay := SharedRelay{ id: 'ab'.repeat(12), relay_id: 'edge', name: 'Saved connection', url: 'ws://127.0.0.1:12345/relay', token: 'fixture' }
	assert manager.attach_shared_relay(project, relay)!
	assert manager.phase == .stopped
	assert os.read_file(include)! == include_text
	plan := config.load_runtime_plan_file(project.config_path)!
	assert plan.relays['edge'].options.bools['autostart']
	assert manager.snapshot().workspace.relays.any(it.id == 'edge')
	saved := os.read_file(project.config_path)!
	assert !manager.attach_shared_relay(project, relay)!
	manager.attach_shared_relay(project, SharedRelay{ ...relay, token: 'different' }) or {
		assert err.msg().contains('同名')
		assert os.read_file(project.config_path)! == saved
		return
	}
	assert false, 'replacing a different Relay should have been refused'
}

fn test_attach_saved_relay_to_running_project_publishes_until_next_restart() ! {
	binary := os.getenv('VHTTPD_RELAY_ATTACH_TEST_RUNTIME')
	if binary == '' { return }
	dir := os.join_path(os.real_path(os.temp_dir()), 'attach-live-relay-' + new_remote_id()!)
	os.mkdir(dir)!
	defer { os.rmdir_all(dir) or {} }
	project := create_project(CreateProjectOptions{ name: 'fixture', parent_dir: dir, template: 'environment' })!
	mut manager := new_manager()
	defer { manager.shutdown() }
	manager.select_project(project)!
	manager.start(project, binary)!
	manager.installation_ready()!
	relay := SharedRelay{ id: 'ab'.repeat(12), relay_id: 'edge', name: 'Saved connection', url: 'ws://127.0.0.1:12345/relay', token: 'fixture' }
	pid := manager.process.pid
	assert manager.attach_shared_relay(project, relay)!
	assert manager.process.pid == pid
	assert manager.config_status.state == .pending
	manager.installation_stop()!
	manager.start(project, binary)!
	manager.installation_ready()!
	manager.refresh_config_status()
	assert manager.config_status.state == .effective
	assert !manager.attach_shared_relay(project, relay)!
}
