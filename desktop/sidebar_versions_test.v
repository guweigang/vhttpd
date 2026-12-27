module main

import host
import ui

fn test_sidebar_keeps_the_connection_status_of_unselected_remote_environments() {
	first := host.RemoteProfile{id: 'first-runtime', server_id: 'server'}
	second := host.RemoteProfile{id: 'second-runtime', server_id: 'server'}
	mut app := Workshop{remote_profiles: [first, second]}
	app.select_remote_profile(first)
	app.receive_remote_sessions(host.RemoteSnapshot{sessions: {
		first.id: host.RemoteSnapshot{
			profile_id: first.id
			connected: true
			sequence: 1
			instance: host.RemoteInstance{ready: true, version: '0.9.5'}
		}
		second.id: host.RemoteSnapshot{
			profile_id: second.id
			connected: true
			sequence: 2
			instance: host.RemoteInstance{ready: true, version: '0.9.6'}
		}
	}})

	app.select_remote_profile(second)
	frame := ui.rect(0, 0, 220, 300)
	config, _, index, colors := app.sidebar_environment_list(frame)
	assert index == 1
	assert config.items[0].description == ui_text('vhttpd 0.9.5 · SSH 已连接')
	assert config.items[1].description == ui_text('vhttpd 0.9.6 · SSH 已连接')
	assert colors[config.items[0].id] == workbench_colors.sidebar_running

	app.receive_remote_sessions(host.RemoteSnapshot{profile_id: first.id, sequence: 3})
	updated, _, _, _ := app.sidebar_environment_list(frame)
	assert updated.items[0].description == ui_text('版本待确认 · 未连接')
	assert updated.items[1].description == config.items[1].description
}

fn test_sidebar_versions_follow_instance_then_its_bound_package() {
	mut app := Workshop{
		server_snapshot: host.ServerSnapshot{
			server_id: 'bullsoft'
			runtimes: [host.RemoteRuntime{id: 'old', version: '0.1.0'}, host.RemoteRuntime{id: 'new', version: '0.2.0'}]
			projects: [host.RemoteProfile{id: 'bodytest', server_id: 'bullsoft', runtime_id: 'new'}]
		}
	}
	profile := host.RemoteProfile{id: 'bodytest', server_id: 'bullsoft', runtime_id: 'old'}
	assert app.remote_environment_version(profile) == '0.2.0'
	assert app.remote_environment_version(host.RemoteProfile{id: 'other', server_id: 'bullsoft', runtime_id: 'old'}) == '0.1.0'
	assert app.remote_environment_version(host.RemoteProfile{id: 'elsewhere', server_id: 'another-server', runtime_id: 'old'}) == ''
	assert app.remote_environment_version(host.RemoteProfile{id: 'unknown', server_id: 'bullsoft'}) == ''
	app.remote_snapshot = host.RemoteSnapshot{profile_id: profile.id, connected: true, instance: host.RemoteInstance{version: '0.3.0'}}
	assert app.remote_environment_version(profile) == '0.3.0'
	assert app.remote_environment_version(host.RemoteProfile{id: 'other', server_id: 'bullsoft', runtime_id: 'old'}) == '0.1.0'
}

fn test_sidebar_local_version_and_unknown_version_labels() {
	mut app := Workshop{runtime_info: host.RuntimeInfo{ready: true, version: '0.2.0'}}
	assert environment_runtime_badge(app.local_environment_version(), '运行中') == 'vhttpd 0.2.0 · 运行中'
	app.runtime_info = host.RuntimeInfo{version: '0.1.0', ready: false}
	assert environment_runtime_badge(app.local_environment_version(), '配置入口') == '版本待确认 · 配置入口'
	assert environment_runtime_badge('', '未连接') == '版本待确认 · 未连接'
}
