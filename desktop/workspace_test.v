module main

import host
import ui

fn fixture_workspace() host.RuntimeWorkspace {
	return host.RuntimeWorkspace{
		known:        true
		applications: [
			host.RuntimeApplication{ id: 'bodytest', label: '体测智能助手', listeners: [host.ApplicationListener{ id: 'web', port: 19887, protocol: 'http' }] },
			host.RuntimeApplication{ id: 'paseo', label: 'Paseo', listeners: [host.ApplicationListener{ id: 'paseo', port: 19901, protocol: 'websocket' }] },
		]
	}
}

fn test_remote_workspace_breadcrumb_round_trip_preserves_instance_tab_and_session() ! {
	server := host.RemoteServer{id: 'a'.repeat(24), name: 'bullsoft', ssh_host: 'fixture', ssh_user: 'operator'}
	profile := host.RemoteProfile{id: 'b'.repeat(24), server_id: server.id, name: 'bodytest',
		ssh_host: server.ssh_host, ssh_user: server.ssh_user, admin_port: 2018, token: 'fixture'}
	mut app := Workshop{remote_servers: [server], remote_profiles: [profile]}
	app.select_remote_profile(profile)
	app.remote_connected_form = app.remote_form()
	app.remote_snapshot = host.RemoteSnapshot{profile_id: profile.id, connected: true, workspace: fixture_workspace()}
	app.server_snapshot = host.ServerSnapshot{server_id: server.id, server: server, connected: true, control_path: '/tmp/fixture-control'}
	app.workspace_page = .logs
	app.workspace_log_application = 'paseo'
	app.workspace_application = 'paseo'
	assert !app.server_page_selected()
	root := ui.screen(workbench_colors.paper, runtime_workspace_view(mut app, 488, 740))
	ui.validate_element_tree(root)!
	trail := root.children.filter(it.id == 'workspace_breadcrumb')[0]
	assert trail.children[0].text == 'bullsoft'
	assert trail.children.last().text == 'bodytest'
	assert trail.children.last().accessibility_value == 'current'
	assert focus_targets(root).any(it.action == 'workspace_parent_server')
	assert app.handle_workspace_event(trail.children[0].action_id)
	assert app.server_page_selected()
	assert app.server_form() == server
	assert app.workspace_server_return_id == profile.id
	assert app.handle_remote_event('remote_close')
	assert !app.server_page_selected()
	assert app.remote_id == profile.id && app.remote_server_id == server.id
	assert app.remote_snapshot.connected && app.remote_snapshot.profile_id == profile.id
	assert same_remote_connection(app.remote_form(), app.remote_connected_form)
	assert app.server_snapshot.control_path == '/tmp/fixture-control'
	assert app.remote_sequence == 0 && app.server_sequence == 0
	assert app.workspace_page == .logs && app.workspace_application == 'paseo'
	assert app.workspace_log_application == 'paseo'
}

fn test_remote_connection_dialog_cancel_restores_the_previous_instance() ! {
	server := host.RemoteServer{id: 'a'.repeat(24), name: 'bullsoft', ssh_host: 'fixture'}
	profile := host.RemoteProfile{id: 'b'.repeat(24), server_id: server.id, name: 'bodytest',
		ssh_host: server.ssh_host, admin_port: 2018, token: 'fixture'}
	mut app := Workshop{remote_servers: [server], remote_profiles: [profile]}
	app.select_remote_profile(profile)
	app.remote_connected_form = app.remote_form()
	app.remote_snapshot = host.RemoteSnapshot{profile_id: profile.id, connected: true}
	app.workspace_page = .configuration
	assert !remote_instances_view(&app, 488).any(it.id == 'remote_close_container')
	assert app.handle_remote_event('remote_edit')
	assert app.remote_connection_edit_active()
	modal := remote_connection_edit_view(&app, ui.rect(0, 0, 760, 660))!
	modal_root := ui.screen(workbench_colors.paper, [button('new', '+ 新建', 0, 0, 80, false, true), modal])
	ui.validate_element_tree(modal_root)!
	items := focus_targets(modal_root)
	assert items.any(it.id == 'remote_admin_port')
	assert items.any(it.id == 'remote_save')
	assert items.any(it.id == 'remote_edit_cancel')
	assert !items.any(it.id == 'new')
	app.remote_admin_port = '9090'
	assert app.handle_remote_event('remote_edit_cancel')
	assert app.remote_id == profile.id && !app.remote_edit_connection
	assert app.remote_admin_port == '2018' && app.workspace_page == .configuration
	assert same_remote_connection(app.remote_form(), app.remote_connected_form)
	assert app.remote_snapshot.connected && app.remote_sequence == 0
	assert app.handle_remote_event('remote_new')
	assert app.remote_id != profile.id
	assert app.handle_remote_event('remote_close')
	assert app.remote_id == profile.id && app.workspace_page == .configuration
}

fn test_remote_instance_edit_button_opens_the_same_dialog_in_both_connection_states() ! {
	server := host.RemoteServer{id: 'a'.repeat(24), name: 'bullsoft', ssh_host: 'fixture', auth_method: 'key'}
	profile := host.RemoteProfile{id: 'b'.repeat(24), server_id: server.id, name: 'desktop-e2e',
		ssh_host: server.ssh_host, admin_port: 2018, token: 'fixture', runtime_id: 'legacy',
		config_path: '/remote/instances/desktop-e2e/vhttpd.toml'}
	mut app := unsafe { workshop }
	previous := *app
	defer { unsafe { *app = previous } }
	unsafe { *app = Workshop{remote_servers: [server], remote_profiles: [profile]} }
	app.select_remote_profile(profile)
	app.remote_connected_form = app.remote_form()
	app.server_snapshot = host.ServerSnapshot{server_id: server.id, server: server, connected: true,
		control_path: '/tmp/fixture-control', root: '/remote'}
	mut fields := []string{}
	for connected in [false, true] {
		app.remote_snapshot = host.RemoteSnapshot{profile_id: profile.id, connected: connected,
			instance: host.RemoteInstance{ready: connected}}
		page_id := if connected { 'runtime_workspace_page' } else { 'remote_instances_page' }
		page := build_window_tree()
		assert page.children.any(it.id == page_id)
		edit := all_focus_targets(page).filter(it.id == 'remote_edit')[0]
		handle_event(edit.action)
		root := build_window_tree()
		ui.validate_element_tree(root)!
		assert root.children.any(it.id == page_id)
		assert root.children.last().id == remote_connection_edit_modal_id
		ids := all_focus_targets(root).map(it.id)
		for id in ['remote_name', 'remote_host', 'remote_port', 'remote_admin_port', 'remote_token', 'remote_save', 'remote_connect'] {
			assert id in ids
		}
		if connected { assert ids == fields } else { fields = ids.clone() }
		app.remote_admin_port = '9090'
		handle_event('remote_edit_cancel')
		assert app.remote_admin_port == '2018' && app.remote_id == profile.id && app.remote_sequence == 0
		assert build_window_tree().children.all(it.id != remote_connection_edit_modal_id)
	}
}

fn test_application_master_detail_keeps_both_selector_and_detail_visible() ! {
	for remote in [false,true] {
		mut app := Workshop{
			projects:[host.Project{name:'shared-runtime'}]
			environment_id:if remote {'fixture-server'} else {''}
			snapshot:host.Snapshot{pid:123,phase:.running,workspace:fixture_workspace()}
			remote_snapshot:host.RemoteSnapshot{workspace:fixture_workspace()}
			workspace_page:.applications
		}
		for width in [488.0,708.0] {
			for id in ['bodytest','paseo'] {
				assert app.handle_workspace_event('workspace_application_'+id)
				root := ui.screen(workbench_colors.paper,runtime_workspace_view(mut app,width,740))
				ui.validate_element_tree(root)!
				selector := root.children.filter(it.id=='workspace_app_selector')[0]
				detail := root.children.filter(it.id=='workspace_app_detail')[0]
				assert selector.frame.x+selector.frame.width < detail.frame.x
				assert selector.frame.y == detail.frame.y
				assert workspace_has_action(selector,'workspace_application_bodytest')
				assert workspace_has_action(selector,'workspace_application_paseo')
				assert workspace_has_action(detail,'workspace_app_logs_'+id)
				assert !workspace_has_action(root,'workspace_app_back')
				assert app.sequence==0 && app.selected==0
			}
		}
	}
}

fn test_workspace_application_action_layout_fits_wide_and_narrow_details() {
	previous_language := workbench_language
	defer { workbench_language = previous_language }
	app := Workshop{projects: [host.Project{name: 'shared-runtime'}]}
	for language in ['zh-CN', 'en'] {
		workbench_language = language
		for remote in [false, true] {
			mut footer_width := 0.0
			for width in [488.0, 900.0] {
				rows := workspace_applications_view(&app, fixture_workspace(), width, 740, remote)
				detail := workbench_text_layout(localize_element(workbench_font_layout(rows.filter(it.id == 'workspace_app_detail')[0])))
				title := detail.children.filter(it.id == 'workspace_application_name')[0].frame
				content := detail.children.filter(it.id == 'workspace_application_details')[0].frame
				header := detail.children.filter(it.id in ['workspace_app_variables_bodytest_container', 'workspace_app_deploy_bodytest_container', 'workspace_app_logs_bodytest_container'])
				assert header.len == if remote { 2 } else { 3 }
				debug := detail.children.filter(it.id == 'workspace_app_debug')
				assert debug.len == if remote { 0 } else { 1 }
				if !remote {
					assert workspace_has_action(debug[0], 'takeover_open')
					assert workspace_has_action(debug[0], 'takeover_database_open')
					assert debug[0].frame.y > content.y + content.height
				}
				for action in header {
					assert action.frame.x + action.frame.width <= detail.frame.width + 0.01
					assert action.frame.y + action.frame.height < content.y
					if width == 900 {
						assert action.frame.y == title.y, '${language} remote=${remote}: ${header.map(it.frame)}'
						assert action.frame.x > title.x + title.width
					} else if !remote {
						assert action.frame.y >= title.y + title.height
					}
				}
				uninstall := detail.children.filter(it.id == 'workspace_uninstall_bodytest_container')[0].frame
				assert uninstall.y > content.y + content.height
				if width == 488 { footer_width = uninstall.width } else { assert uninstall.width == footer_width }
			}
		}
	}
}

fn test_workspace_application_navigation_never_changes_process_owner() ! {
	mut app := Workshop{ projects: [host.Project{ name: 'shared-runtime', config_path: '/fixture/vhttpd.toml' }], snapshot: host.Snapshot{ pid: 123, phase: .running, workspace: fixture_workspace() } }
	assert app.handle_workspace_event('workspace_application_paseo')
	assert app.workspace_application == 'paseo'
	assert app.snapshot.pid == 123 && app.selected == 0 && app.sequence == 0
	rows := runtime_workspace_view(mut app, 560, 740)
	root := ui.screen(workbench_colors.paper, rows)
	for action in ['start', 'stop', 'restart', 'remote_restart'] {
		assert !workspace_has_action(root, action)
	}
	assert menu_button_enabled(root, 'workspace_app_logs_paseo')
	assert app.handle_workspace_event('workspace_app_logs_paseo')
	assert app.workspace_page == .logs && app.workspace_log_application == 'paseo'
	assert app.sequence == 0 && app.snapshot.pid == 123
}

fn test_workspace_pages_validate_local_and_remote_multiapp_trees() ! {
	for remote in [false, true] {
		mut app := Workshop{
			projects:        [host.Project{ name: 'shared-runtime', config_path: '/fixture/vhttpd.toml' }]
			environment_id:  if remote { 'fixture-server' } else { '' }
			remote_name:     'shared-remote'
			snapshot:        host.Snapshot{ phase: .running, pid: 123, workspace: fixture_workspace() }
			remote_snapshot: host.RemoteSnapshot{ connected: true, workspace: fixture_workspace(), instance: host.RemoteInstance{ ready: true, manual_restart: true } }
		}
		for page in [WorkspacePage.environment, .applications, .relay, .configuration, .logs, .variables] {
			app.workspace_page = page
			for width in [488.0, 708.0] {
				root := ui.screen(workbench_colors.paper, runtime_workspace_view(mut app, width, 740))
				ui.validate_element_tree(root)!
			}
		}
	}
}

fn test_workspace_log_pause_resume_and_context_reset() {
	mut app := Workshop{ workspace_logs_follow: true, workspace_log_application: 'paseo' }
	assert app.handle_workspace_event('workspace_logs_pause')
	assert !app.workspace_logs_follow
	assert app.handle_workspace_event('workspace_logs_follow')
	assert app.workspace_logs_follow && !app.workspace_logs_ready
	app.reset_workspace()
	assert app.workspace_log_application == '' && app.workspace_application == ''
	assert app.workspace_page == .environment
}

fn test_cancelled_environment_restart_never_dispatches_stop() {
	mut app := unsafe { workshop }
	saved := *app
	defer { unsafe { *app = saved } }
	unsafe {
		*app = Workshop{
			projects:        [host.Project{ name: 'fixture-runtime' }]
			snapshot:        host.Snapshot{ phase: .running, pid: 123 }
			confirm_restart: fn (_ string, _ string) bool {
				return false
			}
		}
	}
	handle_event('apply_restart')
	assert app.snapshot.phase == .running && !app.restart_after && app.sequence == 0
	select {
		_ := <-app.worker.commands {
			assert false, 'cancelled restart dispatched a lifecycle command'
		}
		else {
		}
	}
}

fn workspace_has_action(element ui.Element, action string) bool {
	if element.id == action { return true }
	return element.children.any(workspace_has_action(it, action))
}

fn test_request_log_has_duration_and_correlation_id() {
	line := workspace_event_line(host.RuntimeEvent{
		kind:   'http.observation'
		fields: {
			'method':         'GET'
			'status':         '200'
			'duration_ms':    '8'
			'observation_id': 'http-123'
			'listener_id':    'web'
		}
	})
	assert line.contains('8 ms') && line.contains('http-123') && line.contains('listener=web')
}

fn test_paused_log_view_preserves_reading_content_while_new_events_arrive() {
	mut app := Workshop{
		workspace_logs_follow: false
		workspace_logs_text:   'previous readable record'
		snapshot:              host.Snapshot{
			workspace: host.RuntimeWorkspace{
				known:  true
				events: [host.RuntimeEvent{
					kind:    'new.request'
					at_unix: 123
					fields:  {
						'status': '200'
					}
				}]
			}
		}
	}
	paused := workspace_logs_view(mut app, 560, 740)
	assert paused.filter(it.id == 'workspace_logs')[0].text == 'previous readable record'
	assert app.handle_workspace_event('workspace_logs_follow')
	resumed := workspace_logs_view(mut app, 560, 740)
	assert resumed.filter(it.id == 'workspace_logs')[0].text.contains('new.request')
	assert app.handle_workspace_event('workspace_app_logs_bodytest')
	assert app.workspace_logs_text == ''
}

fn test_relay_library_returns_to_remote_runtime_workspace() {
	mut app := unsafe { workshop }
	saved := *app
	defer { unsafe { *app = saved } }
	unsafe { *app = Workshop{ environment_id: 'fixture-server', show_shared_relays: true } }
	handle_event('shared_close')
	assert app.show_remote && !app.show_shared_relays
}

fn test_return_from_package_settings_keeps_selected_runtime_in_each_location() {
	first := host.RemoteProfile{ id: 'first', name: 'First', server_id: 'fixture-server' }
	second := host.RemoteProfile{ id: 'second', name: 'Second', server_id: 'fixture-server' }
	mut app := Workshop{ remote_profiles: [first, second] }
	app.select_remote_profile(second)
	app.remote_id = 'fixture-server'
	app.open_environment_projects('fixture-server')
	assert app.remote_id == 'second'
	assert app.environment_id == 'fixture-server'
}

fn test_admin_request_focus_opens_local_logs_without_switching_process_owner() {
	mut app := Workshop{ selected: 2, environment_id: 'fixture-server', show_remote: true, show_takeover: true, snapshot: host.Snapshot{ pid: 123, phase: .running }, workspace_page: .applications, workspace_log_application: 'paseo', workspace_log_search: 'old search' }
	app.focus_request_logs()
	assert app.workspace_page == .logs && app.workspace_log_source == 'stdout'
	assert app.environment_id == '' && !app.show_remote && !app.show_takeover
	assert app.workspace_log_application == '' && app.workspace_log_search == ''
	assert app.selected == 2 && app.snapshot.pid == 123 && app.sequence == 0
}

fn test_failed_local_workspace_opens_unfiltered_process_output() {
	mut app := Workshop{
		selected: 2
		snapshot: host.Snapshot{ phase: .failed, logs: 'startup failed: PID file exists' }
		workspace_log_source: 'relay'
		workspace_log_application: 'wechat'
		workspace_log_search: 'old search'
		workspace_logs_text: 'old log'
		workspace_logs_ready: true
	}
	assert app.handle_workspace_event('workspace_startup_logs')
	assert app.workspace_page == .logs && app.workspace_log_source == 'stdout'
	assert app.workspace_log_application == '' && app.workspace_log_search == ''
	assert app.workspace_logs_follow && !app.workspace_logs_ready && app.workspace_logs_text == ''
	assert app.selected == 2 && app.snapshot.logs == 'startup failed: PID file exists'

	app.workspace_page = .environment
	app.environment_id = 'fixture-server'
	assert app.handle_workspace_event('workspace_startup_logs')
	assert app.workspace_page == .environment
}

// Validate complete windows, including the sidebar: page-only validation cannot
// catch a content action accidentally reusing a navigation control's ID.
fn test_every_workspace_page_validates_with_sidebar_in_both_locations() ! {
	mut app := unsafe { workshop }
	saved := *app
	defer { unsafe { *app = saved } }
	for remote in [false, true] {
		unsafe { *app = Workshop{ projects: [host.Project{ name: 'fixture-runtime', config_path: '/fixture/vhttpd.toml' }], snapshot: host.Snapshot{ phase: .running, pid: 123, workspace: fixture_workspace() } } }
		if remote {
			profile := host.RemoteProfile{ id: 'ab'.repeat(12), server_id: 'cd'.repeat(12), name: 'fixture-remote', ssh_host: 'fixture', token: 'fixture-admin' }
			app.remote_profiles = [profile]
			app.select_remote_profile(profile)
			app.remote_connected_form = app.remote_form()
			app.remote_snapshot = host.RemoteSnapshot{ profile_id: profile.id, connected: true, workspace: fixture_workspace(), instance: host.RemoteInstance{ ready: true } }
		}
		for page in [WorkspacePage.environment, .applications, .relay, .configuration, .logs, .variables] {
			app.workspace_page = page
			ui.validate_element_tree(build_window())!
		}
		app.workspace_page = .relay
		assert app.handle_workspace_event('workspace_relay_library')
		assert app.show_shared_relays && !app.show_remote
	}
}

fn test_environment_actions_are_grouped_by_scope_after_localization() ! {
	previous := workbench_language
	defer { workbench_language = previous }
	for language in ['zh-CN', 'en'] {
		workbench_language = language
		for remote in [false, true] {
			mut app := Workshop{
				projects: [host.Project{name: 'demo', config_path: '/demo/vhttpd.toml'}]
				environment_id: if remote { 'server' } else { '' }
				remote_snapshot: host.RemoteSnapshot{connected: true}
			}
			for width in [488.0, 708.0] {
				tree := ui.screen(workbench_colors.paper, runtime_workspace_view(mut app, width, 660))
				root := workbench_text_layout(localize_element(workbench_font_layout(tree)))
				ui.validate_element_tree(root)!
				groups := root.children.filter(it.id in ['workspace_controls', 'workspace_access', 'workspace_connection'])
				assert groups.len == if remote { 3 } else { 2 }
				assert workspace_has_action(groups[0], if remote { 'remote_start' } else { 'start' })
				assert workspace_has_action(groups[1], 'profile_environment')
				assert workspace_has_action(groups[1], if remote { 'remote_open' } else { 'admin' })
				if remote {
					assert workspace_has_action(groups[2], 'remote_disconnect')
					assert workspace_has_action(groups[2], 'remote_edit')
				} else {
					assert workspace_has_action(groups[1], 'workspace_mcp')
					assert workspace_has_action(groups[1], 'folder')
				}
				mut bottom := 0.0
				for group in groups {
					assert group.accessibility_role == 'group'
					assert group.frame.y > bottom
					bottom = group.frame.y + group.frame.height
					body := group.children.last()
					for i, action in body.children {
						assert action.frame.x + action.frame.width <= body.frame.width + 0.01
						assert action.frame.y + action.frame.height <= body.frame.height + 0.01
						if i > 0 {
							prev := body.children[i - 1].frame
							assert action.frame.y >= prev.y + prev.height || action.frame.x >= prev.x + prev.width
						}
					}
				}
				assert groups[1].children.last().children[0].id == 'profile_environment_container'
				assert root.children.filter(it.id == 'workspace_lifecycle_hint')[0].frame.y > bottom
			}
		}
	}
}
