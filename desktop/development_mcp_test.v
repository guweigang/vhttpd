module main

import devmcp
import host
import os
import time
import ui

fn test_global_mcp_can_start_without_a_selected_target() ! {
	mut app := Workshop{}
	initial := ui.screen(workbench_colors.paper, development_mcp_view(&app, 510))
	assert menu_button_enabled(initial, 'mcp_start')
	assert menu_button_enabled(initial, 'mcp_source_open')
	ui.validate_element_tree(initial)!
	app.projects = [host.Project{ name: 'environment', config_path: '/fixture/vhttpd.toml', workdir: '/fixture' }]
	app.development_apps = [host.DevelopmentApplication{ id: 'alpha', label: 'Alpha', root: '/fixture/apps/alpha' }]
	app.development_application = 'alpha'
	assert menu_button_enabled(ui.screen(workbench_colors.paper, development_mcp_view(&app, 510)), 'mcp_start')
	app.development_service = &devmcp.Service{ url: 'http://127.0.0.1:12345/mcp', token: 'fixture-only' }
	active := development_mcp_view(&app, 510)
	assert mcp_control_enabled(ui.screen(workbench_colors.paper, active), 'mcp_application')
	assert active.filter(it.id == 'mcp_connection_config')[0].readonly
	public_url := active.filter(it.id == 'mcp_relay_url')[0]
	setup := active.filter(it.id == 'mcp_public_setup_title')[0]
	last_tip := active.filter(it.id == 'mcp_public_setup_2')[0]
	publish := active.filter(it.id == 'mcp_relay_read_container')[0]
	assert public_url.frame.y + public_url.frame.height < setup.frame.y
	assert last_tip.frame.y + last_tip.frame.height < publish.frame.y
	for width in [510.0, 708.0] {
		app.development_message = '全局 MCP 已开启。'
		for remote in ['', 'test-host'] {
			app.environment_id = remote
			page := development_mcp_view(&app, width)
			config := page.filter(it.id == 'mcp_connection_config')[0]
			status := page.filter(it.id == 'mcp_status')[0]
			assert config.frame.y > status.frame.y + status.frame.height
			assert menu_button_enabled(ui.screen(workbench_colors.paper, page), 'mcp_stop')
			assert page.any(it.id == 'mcp_public_setup_title') == (remote == '')
			ui.validate_element_tree(ui.screen(workbench_colors.paper, page))!
		}
	}
	app.environment_id = ''
	ui.validate_element_tree(ui.screen(workbench_colors.paper, active))!
	app.development_pending = true
	assert !mcp_control_enabled(ui.screen(workbench_colors.paper, development_mcp_view(&app, 510)), 'mcp_application')
}

fn test_mcp_connection_configuration_uses_the_current_appearance() {
	previous := workbench_appearance_mode
	defer {
		workbench_appearance_mode = previous
		apply_workbench_appearance()
	}
	app := Workshop{
		development_service: &devmcp.Service{url: 'http://127.0.0.1:12345/mcp', token: 'fixture-only'}
	}
	for mode in [ui.ComponentThemeMode.dark, .light] {
		workbench_appearance_mode = mode
		apply_workbench_appearance()
		config := development_mcp_view(&app, 510).filter(it.id == 'mcp_connection_config')[0]
		assert config.readonly
		assert config.text_style.color == workbench_colors.ink
		assert config.box.bg == workbench_colors.sidebar
	}
}

fn test_public_mcp_uses_the_saved_remote_hub_before_the_agent_connects() {
	app := Workshop{
		development_service: &devmcp.Service{url: 'http://127.0.0.1:12345/mcp', token: 'fixture-only'}
		default_relay_binding: host.DefaultRelayBinding{target_id: 'bodytest-id', connection_id: 'saved-relay'}
		remote_profiles: [host.RemoteProfile{id: 'bodytest-id', name: 'bodytest', ssh_host: 'fixture.example.test'}]
		shared_relays: [host.SharedRelay{id: 'saved-relay', relay_id: 'edge', url: 'wss://mcp.example.test/vhttpd/relay'}]
	}
	page := development_mcp_view(&app, 510)
	assert page.any(it.id == 'mcp_default_hub')
	assert page.any(it.id == 'mcp_default_hub_id')
	assert page.any(it.id == 'mcp_default_hub_wss')
	assert !page.any(it.id == 'mcp_relay_target')
	assert app.default_public_mcp_url() == 'https://mcp.example.test/mcp'
}

fn test_mcp_environment_switch_refreshes_catalog_and_clears_missing_config_error() ! {
	root := os.join_path(os.real_path(os.temp_dir()), 'mcp-catalog-${os.getpid()}-${time.sys_mono_now()}')
	os.mkdir(root)!
	defer { os.rmdir_all(root) or {} }
	valid := host.create_project(host.CreateProjectOptions{ name: 'api-playground', parent_dir: root, template: 'vjsx-api' })!
	missing := host.Project{ name: 'relay-review', config_path: root + '/removed/vhttpd.toml', workdir: root + '/removed' }
	mut app := Workshop{ projects: [valid, missing], selected: 1 }
	app.refresh_development_apps()
	assert app.development_apps.len == 0
	assert app.development_application == ''
	assert app.development_message.contains('配置文件不存在')
	app.selected = 0
	app.sync_development_apps()
	assert app.development_catalog_project == valid
	assert app.development_apps.len > 0
	assert app.development_message == ''
	assert menu_button_enabled(ui.screen(workbench_colors.paper, development_mcp_view(&app, 510)), 'mcp_start')
	app.selected = 0
	app.sync_development_apps()
	assert app.development_message == ''
	// Successful manual refresh also clears errors from a previous operation.
	app.development_message = 'failed to open file: relay-review/vhttpd.toml'
	app.refresh_development_apps()
	assert app.development_message == ''
	assert app.development_catalog_project == valid
}

fn mcp_control_enabled(element ui.Element, id string) bool {
	if element.id == id { return element.enabled && !element.hidden }
	for child in element.children { if mcp_control_enabled(child, id) { return true } }
	return false
}

fn test_environment_mcp_button_uses_registered_target_and_opens_global_settings() ! {
	first := host.Project{ name: 'First', config_path: '/fixture/first/vhttpd.toml' }
	second := host.Project{ name: 'Second', config_path: '/fixture/second/vhttpd.toml' }
	mut app := Workshop{ projects: [first, second], selected: 1 }
	local := app.workspace_mcp_target() or { return error('missing local MCP target') }
	assert local == {'name': second.name, 'environment_id': devmcp.environment_id(second)}
	local_view := ui.screen(workbench_colors.paper, runtime_workspace_view(mut app, 510, 650))
	assert menu_button_enabled(local_view, 'workspace_mcp')
	assert app.handle_development_event('workspace_mcp')
	assert app.show_development
	assert isnil(app.development_service)
	app.show_development = false
	server := host.RemoteServer{ id: 'a'.repeat(24), name: 'Host', ssh_host: 'example.invalid' }
	profile := host.RemoteProfile{
		id: 'b'.repeat(24)
		server_id: server.id
		name: 'Remote'
		config_path: '/remote/vhttpd.toml'
		runtime_id: 'test'
		token: 'private-fixture'
	}
	app.remote_servers = [server]
	app.remote_profiles = [profile]
	app.select_remote_profile(profile)
	remote := app.workspace_mcp_target() or { return error('missing remote MCP target') }
	assert remote == {'name': profile.name, 'target_id': profile.id, 'host_id': server.id}
	remote_view := ui.screen(workbench_colors.paper, remote_instances_view(&app, 510))
	assert menu_button_enabled(remote_view, 'workspace_mcp')
	assert app.handle_development_event('workspace_mcp')
	assert app.show_development
	app.workspace_page = .applications
	other_tab := ui.screen(workbench_colors.paper, runtime_workspace_view(mut app, 510, 650))
	assert !menu_button_enabled(other_tab, 'workspace_mcp')
	app.remote_id = 'stale-selection'
	assert app.workspace_mcp_target() == none
}
