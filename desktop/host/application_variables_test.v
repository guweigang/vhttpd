module host

import app_variables
import encoding.base64
import os

fn test_remote_variable_list_refreshes_stale_runtime_binding() ! {
	$if !windows {
		directory := os.join_path(os.real_path(os.temp_dir()), 'vhttpd-variable-test-' + new_remote_id()!)
		os.mkdir(directory)!
		data_dir := os.getenv_opt('VHTTPD_DESKTOP_DATA_DIR')
		os.setenv('VHTTPD_DESKTOP_DATA_DIR', directory, true)
		defer {
			if previous := data_dir {
				os.setenv('VHTTPD_DESKTOP_DATA_DIR', previous, true)
			} else {
				os.unsetenv('VHTTPD_DESKTOP_DATA_DIR')
			}
			os.rmdir_all(directory) or {}
		}
		os.write_file(directory + '/control', '')!
		root := '/fixture/vhttpd-workbench'
		config_path := root + '/instances/test/vhttpd.toml'
		project_id := 'bc'.repeat(12)
		stale := 'sha256-' + 'ab'.repeat(32)
		current := 'sha256-' + 'cd'.repeat(32)
		server := RemoteServer{ id: 'de'.repeat(12), ssh_host: 'fixture' }
		config := base64.encode_str('[admin]\nport = 19987\nhost = "127.0.0.1"\ntoken = "fixture-only"\n')
		fixture := '#!/bin/sh\ncase "$(cat)" in\n' +
			'*VHTTPD_PLATFORM*) printf "%s\\n" VHTTPD_PLATFORM:linux-amd64 VHTTPD_ROOT:${base64.encode_str(root)} VHTTPD_RUNTIME:${current}:MC45LjM=: ;;\n' +
			'*VHTTPD_PROJECT*) printf "%s\\n" VHTTPD_PROJECT:${base64.encode_str(config_path)}:${project_id}:${current} ;;\n' +
			'*${current}*--workbench-application-variables*) printf \'%s\\n\' \'{"entries":[{"name":"TOKEN","secret":true,"configured":true}],"can_import_credentials":true}\' ;;\n' +
			'*--workbench-application-variables*) exit 1 ;;\n' +
			'*base64*) printf "%s\\n" ${config} ;;\n' +
			'*) exit 1 ;; esac\n'
		ssh := directory + '/ssh'
		os.write_file(ssh, fixture)!
		os.chmod(ssh, 0o700)!
		mut session := ServerSession{
			server:         server
			ssh_executable: ssh
			directory:      directory
			state:          ServerSnapshot{
				connected: true
				root:      root
				projects:  [RemoteProfile{ id: project_id, name: 'test', config_path: config_path, runtime_id: stale }]
				runtimes:  [RemoteRuntime{ id: stale, path: root + '/runtimes/' + stale }]
			}
		}
		variables := session.edit_remote_application_variables(ServerCommand{
			server:                server
			project_id:            project_id
			name:                  'wechat'
			application_variables: app_variables.Request{ change: app_variables.Change{ action: 'list' } }
		})!
		assert session.state.projects[0].runtime_id == current
		assert !variables.can_import_credentials
		assert variables.entries == [app_variables.Entry{ name: 'TOKEN', secret: true, configured: true }]
	}
}
