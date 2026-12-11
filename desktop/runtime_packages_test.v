module main

import host
import ui

fn runtime_element_text(element ui.Element) string {
	mut text := element.text
	for child in element.children { text += '\n' + runtime_element_text(child) }
	return text
}

fn runtime_element_action(element ui.Element, id string) bool {
	if element.id == id { return element.enabled }
	return element.children.any(runtime_element_action(it, id))
}

fn runtime_element(element ui.Element, id string) ?ui.Element {
	if element.id == id { return element }
	for child in element.children { if found := runtime_element(child, id) { return found } }
	return none
}

fn runtime_flow_fixture() Workshop {
	server := host.RemoteServer{ id: 'bullsoft', name: 'bullsoft', ssh_host: 'example.test', ssh_user: 'test', ssh_port: 22 }
	return Workshop{
		runtime_server_id: 'bullsoft'
		environment_id:    'bullsoft'
		remote_id:         'bullsoft'
		remote_name:       'bullsoft'
		remote_host:       'example.test'
		remote_user:       'test'
		remote_port:       '22'
		remote_snapshot:   host.RemoteSnapshot{ profile_id: 'bodytest' }
		remote_servers:    [server]
		server_snapshot:   host.ServerSnapshot{
			server_id: 'bullsoft'
			server:    server
			connected: true
			platform:  'linux-amd64'
			root:      '/runtime'
			message:   '远端连接库已刷新。'
			runtimes:  [
				host.RemoteRuntime{ id: 'old', version: '0.1.0', release_tag: 'build-old' },
				host.RemoteRuntime{ id: 'new', version: '0.1.0', release_tag: 'build-new' },
			]
			projects:  [
				host.RemoteProfile{ id: 'bodytest', name: 'bodytest', runtime_id: 'old', config_path: '/runtime/instances/bodytest/vhttpd.toml' },
				host.RemoteProfile{ id: 'other', name: 'other', runtime_id: 'new', config_path: '/runtime/instances/other/vhttpd.toml' },
			]
			upgrades:  [
				host.RemoteRuntimeUpgrade{ id: 'old-operation', config_path: '/runtime/instances/bodytest/vhttpd.toml', phase: 'completed', previous_id: 'new', target_id: 'old' },
				host.RemoteRuntimeUpgrade{ id: 'other-operation', config_path: '/runtime/instances/other/vhttpd.toml', phase: 'completed' },
			]
		}
	}
}

fn test_remote_runtime_download_keeps_catalog_and_reports_the_matching_result() ! {
	mut app := runtime_flow_fixture()
	app.show_runtime = true
	app.show_runtime_downloads = true
	app.runtime_downloads = [
		host.RuntimeDownload{tag: 'v0.9.5', platform: 'linux-amd64'},
		host.RuntimeDownload{tag: 'v0.9.4', platform: 'linux-amd64'},
	]
	app.runtime_selected_tag = 'v0.9.5'
	assert app.handle_runtime_catalog_event('runtime_install_selected')
	assert app.show_runtime_downloads
	command := <-app.server_worker.commands
	assert command.action == .install && command.release_tag == 'v0.9.5'
	assert command.server.id == 'bullsoft'
	assert app.handle_runtime_catalog_event('runtime_install_selected')
	assert app.handle_runtime_catalog_event('runtime_release_1')
	assert app.runtime_selected_tag == 'v0.9.5'
	select {
		_ := <-app.server_worker.commands { assert false, 'Duplicate runtime install enqueued' }
		else {}
	}

	running := ui.screen(workbench_colors.paper, runtime_settings_view(app, 488))
	ui.validate_element_tree(running)!
	notice := runtime_element(running, 'runtime_catalog_notice') or { panic('missing catalog progress') }
	assert notice.children.any(it.accessibility_role == 'progressbar')
	assert runtime_element_text(notice).contains('v0.9.5')

	failure := host.OperationResult{sequence: command.sequence, action: 'install', error: true, message: 'checksum failed'}
	app.receive_remote_catalog_install('another-host', host.ServerSnapshot{runtime_result: failure})
	assert app.runtime_catalog_install.pending()
	app.receive_remote_catalog_install('bullsoft', host.ServerSnapshot{runtime_result: failure})
	app.server_busy = false
	failed := ui.screen(workbench_colors.paper, runtime_settings_view(app, 488))
	assert runtime_element_text(failed).contains('checksum failed')
	assert app.show_runtime_downloads && app.can_install_selected_runtime()

	assert app.handle_runtime_catalog_event('runtime_install_selected')
	retry := <-app.server_worker.commands
	app.receive_remote_catalog_install('bullsoft', host.ServerSnapshot{
		runtime_result: host.OperationResult{sequence: retry.sequence, action: 'install', message: 'package installed'}
		created: host.RemoteProfile{id: 'first-environment'}
	})
	app.server_busy = false
	finished := ui.screen(workbench_colors.paper, runtime_settings_view(app, 488))
	ui.validate_element_tree(finished)!
	assert runtime_element_text(finished).contains('package installed')
	assert app.show_runtime_downloads && !app.can_install_selected_runtime()
	assert app.server_created_ids['bullsoft'] == 'first-environment'
	assert app.handle_runtime_catalog_event('runtime_catalog_close')
	assert app.show_runtime && !app.show_runtime_downloads
}

fn test_runtime_page_defaults_to_current_binding_and_hides_history() ! {
	app := runtime_flow_fixture()
	assert app.selected_upgrade_project() == 'bodytest'
	assert app.selected_server_runtime() == 'old'
	for width in [488.0, 708.0] {
		root := ui.screen(workbench_colors.paper, runtime_remote_view(app, width))
		ui.validate_element_tree(root)!
		text := runtime_element_text(root)
		install := runtime_element(root, 'server_install_container') or { panic('missing download action') }
		remove := runtime_element(root, 'remove_remote_runtime_old_container') or { panic('missing remove action') }
		assert install.frame.width < width / 2
		assert remove.frame.width < width / 2
		assert text.contains('此环境正在使用')
		assert !text.contains('升级成功')
		assert !text.contains('远端连接库已刷新')
		assert !runtime_element_action(root, 'server_upgrade')
		assert !runtime_element_action(root, 'server_create')
	}
}

fn test_package_selection_only_changes_the_preview_until_confirmed() {
	mut app := runtime_flow_fixture()
	app.handle_server_event('server_runtime_choice_new')
	assert app.selected_server_runtime() == 'new'
	assert app.server_sequence == 0
	root := ui.screen(workbench_colors.paper, runtime_remote_view(app, 488))
	assert runtime_element_action(root, 'server_upgrade')
	switch_action := runtime_element(root, 'server_upgrade_container') or { panic('missing switch action') }
	preview := runtime_element(root, 'runtime_switch_preview') or { panic('missing switch preview') }
	assert switch_action.frame.y >= preview.frame.y + preview.frame.height
	assert switch_action.frame.x + switch_action.frame.width == 488
	text := runtime_element_text(root)
	assert text.contains('当前：vhttpd 0.1.0 · build-old')
	assert text.contains('目标：vhttpd 0.1.0 · build-new')
	assert text.contains('全部应用将短暂停机')
	assert menu_button_enabled(root, 'runtime_history_toggle')
	assert !text.contains('历史记录 · bodytest')
	app.handle_server_event('runtime_history_toggle')
	history := runtime_element_text(ui.screen(workbench_colors.paper, runtime_remote_view(app, 488)))
	assert history.contains('历史记录 · bodytest')
	assert !history.contains('历史记录 · other')
}

fn test_only_a_new_upgrade_from_this_flow_is_shown_as_a_result() {
	mut app := runtime_flow_fixture()
	app.runtime_operation_sequence = 8
	app.runtime_operation_server = 'bullsoft'
	app.runtime_upgrade_before = ['old-operation', 'other-operation']
	app.server_snapshot = host.ServerSnapshot{ ...app.server_snapshot, runtime_result: host.OperationResult{ sequence: 8, action: 'upgrade', target: 'bodytest' }, upgrades: app.server_snapshot.upgrades.clone() }
	old := runtime_element_text(ui.screen(workbench_colors.paper, runtime_remote_view(app, 488)))
	assert !old.contains('本次切换已完成')
	mut upgrades := app.server_snapshot.upgrades.clone()
	upgrades << host.RemoteRuntimeUpgrade{ id: 'new-operation', config_path: '/runtime/instances/bodytest/vhttpd.toml', target_id: 'new', phase: 'completed' }
	app.server_snapshot = host.ServerSnapshot{ ...app.server_snapshot, upgrades: upgrades }
	current := runtime_element_text(ui.screen(workbench_colors.paper, runtime_remote_view(app, 488)))
	assert current.contains('本次切换已完成 · bodytest')
}

fn test_current_package_is_visible_first_and_creation_feedback_does_not_overlap() ! {
	mut app := runtime_flow_fixture()
	app.server_snapshot = host.ServerSnapshot{ ...app.server_snapshot, runtimes: app.server_snapshot.runtimes.reverse() }
	root := ui.screen(workbench_colors.paper, runtime_remote_view(app, 488))
	library := runtime_element(root, 'workbench_list_installed_packages') or { panic('missing package library') }
	assert all_focus_targets(library)[0].action == 'server_runtime_choice_old'
	app.handle_server_event('runtime_create_open')
	app.runtime_form_error = '端口请填写数字'
	create := ui.screen(workbench_colors.paper, runtime_remote_view(app, 488))
	ui.validate_element_tree(create)!
	create_library := runtime_element(create, library.id) or { panic('missing shared package library') }
	assert create_library.frame == library.frame
	assert runtime_element(create, 'server_upgrade_environment') == none
	name := runtime_element(create, 'server_instance_name') or { panic('missing name input') }
	assert name.kind == .text_field && name.enabled && name.frame.y < create_library.frame.y
	text := runtime_element_text(create)
	assert text.contains('1. 新建运行环境') && text.contains('3. 配置新运行环境')
	assert !runtime_element_action(create, 'server_upgrade')
	assert runtime_element(create, 'remove_remote_runtime_old_container') == none
	button := runtime_element(create, 'server_create_container') or { panic('missing create action') }
	feedback := runtime_element(create, 'runtime_operation_error') or { panic('missing error feedback') }
	assert feedback.frame.y >= button.frame.y + button.frame.height
}

fn test_runtime_create_prefill_uses_the_target_host_inventory() {
	mut app := runtime_flow_fixture()
	app.server_snapshot = host.ServerSnapshot{
		...app.server_snapshot
		discovery_revision: 1
		creation_names: ['my-vhttpd', 'my-vhttpd-2']
		creation_ports: [2019, 19881, 19882]
	}
	app.remote_profiles = [
		host.RemoteProfile{server_id: 'bullsoft', name: 'my-vhttpd-3', admin_port: 2020},
		host.RemoteProfile{server_id: 'other', name: 'my-vhttpd-4', admin_port: 2021},
	]
	app.open_runtime_create()
	assert app.server_instance_name == 'my-vhttpd-4'
	assert app.server_admin_port == '2021'
	assert app.server_web_port == '19883'
	app.server_instance_name = 'custom'
	app.prefill_runtime_create()
	assert app.server_instance_name == 'custom'
}

fn test_runtime_creation_reuses_the_package_selection_without_changing_switch_preview() ! {
	mut app := runtime_flow_fixture()
	for width in [320.0, 488.0] {
		root := ui.screen(workbench_colors.paper, runtime_remote_view(app, width))
		entry := runtime_element(root, 'runtime_create_open_container') or { panic('missing create entry') }
		library := runtime_element(root, 'workbench_list_installed_packages') or { panic('missing package library') }
		assert entry.frame.y + entry.frame.height < library.frame.y
		assert entry.frame.x + entry.frame.width <= width
	}
	app.handle_server_event('server_runtime_choice_new')
	app.handle_server_event('runtime_create_open')
	assert app.selected_create_runtime() == 'new'
	app.handle_server_event('server_runtime_choice_old')
	assert app.selected_create_runtime() == 'old'
	app.handle_server_event('runtime_create_back')
	assert app.selected_upgrade_project() == 'bodytest'
	assert app.selected_server_runtime() == 'new'
}
