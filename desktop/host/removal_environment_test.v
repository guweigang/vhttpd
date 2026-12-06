module host

import os
import net
import time

fn test_missing_or_invalid_config_can_be_removed_without_changing_files() ! {
	root := os.join_path(os.real_path(os.temp_dir()), 'stale-environment-${os.getpid()}-${time.sys_mono_now()}')
	os.mkdir_all(root)!
	defer { os.rmdir_all(root) or {} }
	registry := root + '/projects.json'
	for missing in [true, false] {
		project := create_project(CreateProjectOptions{ name: if missing {
			'missing'
		} else {
			'invalid'
		}, parent_dir: root, template: 'environment' })!
		save_projects(registry, [project])!
		if missing {
			os.rm(project.config_path)!
		} else {
			os.write_file(project.config_path, 'THIS IS NOT TOML')!
		}
		os.write_file(project.workdir + '/customer-data', 'KEEP')!
		mut manager := new_manager()
		manager.select_project(project)!
		manager.remove_environment(registry, project.config_path)!
		assert load_projects(registry, [])!.len == 0
		assert manager.project.config_path == ''
		assert manager.message.contains('失效')
		assert os.read_file(project.workdir + '/customer-data')! == 'KEEP'
		if missing {
			assert !os.exists(project.config_path)
		} else {
			assert os.read_file(project.config_path)! == 'THIS IS NOT TOML'
		}
	}
}

fn test_missing_config_retains_known_port_guard_and_other_registrations() ! {
	root := os.join_path(os.real_path(os.temp_dir()), 'stale-environment-port-${os.getpid()}-${time.sys_mono_now()}')
	os.mkdir_all(root)!
	defer { os.rmdir_all(root) or {} }
	project := create_project(CreateProjectOptions{ name: 'missing', parent_dir: root, template: 'environment' })!
	other := create_project(CreateProjectOptions{ name: 'retained', parent_dir: root, template: 'environment' })!
	registry := root + '/projects.json'
	save_projects(registry, [project, other])!
	mut manager := new_manager()
	manager.select_project(project)!
	port := manager.info.admin_port
	os.rm(project.config_path)!
	mut external := net.listen_tcp(.ip, '127.0.0.1:${port}')!
	mut refused := false
	manager.remove_environment(registry, project.config_path) or { refused = true }
	assert refused
	assert load_projects(registry, [])!.len == 2
	external.close()!
	manager.remove_environment(registry, project.config_path)!
	assert load_projects(registry, [])! == [other]
}
