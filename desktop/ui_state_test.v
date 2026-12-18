module main

import host
import app_bundle
import app_variables
import math
import os
import json2 as json
import time
import ui

fn test_linux_title_fits_existing_logical_frame() {
	$if linux {
		original := label('title', '运行环境', 0, 0, 400, 24, workbench_colors.ink)
		adapted := linux_pixel_layout(original)
		assert adapted.text_style.size * 96.0 / 72.0 <= adapted.frame.height
		assert adapted.frame == original.frame
		assert adapted.text == original.text
	}
}

fn test_linux_small_project_window_preserves_readable_logs() ! {
	$if linux {
		mut app := unsafe { workshop }
		saved := *app
		defer { unsafe { *app = saved } }
		unsafe {
			*app = Workshop{projects: [host.Project{name: 'small-window', config_path: '/tmp/fixture/vhttpd.toml', workdir: '/tmp/fixture'}], workspace_page: .logs}
		}
		root := build_window()
		page := root.children.filter(it.id == 'runtime_workspace_page')
		assert page.len == 1
		logs := page[0].children.filter(it.id == 'workspace_logs')
		assert logs.len == 1 && logs[0].readonly
		assert logs[0].frame.height >= 120
		ui.validate_element_tree(root)!
	}
}

fn test_runtime_version_picker_requires_explicit_compatible_selection() ! {
	mut app := unsafe { workshop }
	app.environment_id = ''
	app.runtime_server_id = ''
	app.runtime_busy = false
	app.runtime_catalog_busy = false
	app.snapshot = host.Snapshot{}
	app.runtime_selected_tag = ''
	app.runtime_downloads = [host.RuntimeDownload{tag: 'v0.1.0-dev.gaaaaaaaaaaaa', channel: 'development', platform: host.local_runtime_platform(), published_at: '2026-10-25T00:00:00Z'}]
	assert !app.can_install_selected_runtime()
	app.handle_runtime_catalog_event('runtime_release_0')
	assert app.can_install_selected_runtime()
	for width in [320.0, 510.0] {
		root := ui.screen(workbench_colors.paper, runtime_downloads_view(app, width))
		ui.validate_element_tree(root)!
		releases := focus_targets(root).filter(it.id.starts_with('runtime_release_'))
		assert releases.map(it.action) == ['runtime_release_0'] && releases[0].selected
	}
	app.snapshot = host.Snapshot{pid: 123, phase: .running}
	assert !app.can_install_selected_runtime()
	app.snapshot = host.Snapshot{}
	app.runtime_server_id = 'different-server'
	assert !app.can_install_selected_runtime()
	app.runtime_server_id = ''
	app.runtime_downloads = []host.RuntimeDownload{}
	app.runtime_selected_tag = ''
}

fn test_keyboard_focus_order_skips_unavailable_controls_and_reverses() ! {
	root := ui.screen(workbench_colors.paper, [
		ui.view('workbench_sidebar', ui.rect(0, 0, 200, 500), ui.BoxStyle{}, [button('nav', 'Navigation', 0, 0, 100, false, true)]),
		ui.scroll('form', ui.rect(200, 0, 500, 500), workbench_colors.paper, [
			input('first', '', 'First', 0, 20, 200, true),
			input('disabled', '', 'Unavailable', 0, 70, 200, false),
			ui.Element{...input('secret', '', 'Password', 0, 700, 200, true), secure: true},
			button('submit', 'Connect', 0, 760, 100, true, true),
		])])
	targets := focus_targets(root)
	assert targets.map(it.id) == ['nav', 'first', 'secret', 'submit']
	forward := next_focus_target(targets, 'first', false) or { return error('missing forward focus') }
	assert forward.id == 'secret'
	reverse := next_focus_target(targets, 'secret', true) or { return error('missing reverse focus') }
	assert reverse.id == 'first'
	wrap := next_focus_target(targets, 'submit', false) or { return error('missing wrap focus') }
	assert wrap.id == 'nav'
	back := next_focus_target(targets, 'nav', true) or { return error('missing backward wrap') }
	assert back.id == 'submit'
	assert targets[2].scroll == 'form' && targets[2].frame.y == 700
	assert root.children[1].children[0].submit_id == 'form_submit'
}

fn test_shared_button_feedback_changes_only_the_background_of_enabled_buttons() {
	id := 'button_feedback_fixture'
	target := '${id}_container'
	mut feedback := ButtonFeedback{pending: id}
	defer { ui.clear_animation(target) }
	background := workbench_colors.primary_background
	foreground := workbench_colors.primary_foreground
	feedback.paint(id, background, foreground, false)
	feedback.finish_frame()
	assert ui.animation_info(target).status == .idle
	assert feedback.pending == '' && feedback.active == ''
	feedback.pending = id
	feedback.paint(id, background, foreground, true)
	feedback.finish_frame()
	animation := ui.animation_info(target)
	assert animation.status == .running
	assert animation.animated_properties == ['background']
	assert animation.duration == 0.16
	assert button_feedback_tint(background, foreground) != background
	assert button_feedback_progress(0.0) == 0.0
	assert button_feedback_progress(0.2) == 1.0
	assert button_feedback_progress(1.0) == 0.0
	// A button that disappears or becomes disabled should release its tint.
	feedback.paint(id, background, foreground, false)
	feedback.finish_frame()
	assert feedback.active == ''
	assert ui.animation_info(target).status == .idle
}

fn test_runtime_loading_states_keep_the_cancel_button_in_keyboard_order() ! {
	mut app := Workshop{}
	for stage in ['正在下载 v0.9.1…', '正在校验 SHA256…'] {
		app.runtime_busy = true
		app.runtime_message = stage
		rows := runtime_local_view(app, 320)
		notice := rows.filter(it.id == 'runtime_notice')[0]
		spinner := notice.children.filter(it.id == 'runtime_notice_loading')[0]
		assert spinner.accessibility_role == 'progressbar'
		assert spinner.accessibility_label == ui_text(stage)
		assert notice.children[0].frame.x + notice.children[0].frame.width < spinner.frame.x
		root := ui.screen(workbench_colors.paper, rows)
		ui.validate_element_tree(root)!
		assert focus_targets(root).map(it.id) == ['runtime_cancel']
	}
	app.runtime_busy = false
	rows := runtime_local_view(app, 320)
	assert !rows.filter(it.id == 'runtime_notice')[0].children.any(it.accessibility_role == 'progressbar')
	assert !rows.any(it.id == 'runtime_cancel')
	app.runtime_catalog_busy = true
	catalog := ui.screen(workbench_colors.paper, runtime_downloads_view(app, 320))
	ui.validate_element_tree(catalog)!
	assert focus_targets(catalog).map(it.id) == ['runtime_catalog_cancel']
}

fn test_runtime_catalog_header_has_a_breadcrumb_and_one_right_aligned_back_button() ! {
	for width in [488.0, 708.0] {
		mut app := Workshop{show_runtime: true, show_runtime_downloads: true, runtime_catalog_busy: true}
		rows := runtime_settings_view(&app, width)
		root := ui.screen(workbench_colors.paper, rows)
		ui.validate_element_tree(root)!
		trail := rows.filter(it.id == 'runtime_catalog_breadcrumb')[0]
		back := rows.filter(it.id == 'runtime_catalog_close_container')[0]
		assert trail.accessibility_role == 'navigation'
		assert trail.frame.y == back.frame.y
		assert trail.frame.width < back.frame.x
		assert back.frame.x + back.frame.width == width
		assert trail.children.last().accessibility_value == 'current'
		focus := focus_targets(root)
		assert focus[0].action == 'runtime_catalog_close'
		assert focus[1].id == 'runtime_catalog_close'
		assert focus.last().id == 'runtime_catalog_cancel'
		assert !focus.any(it.id == 'runtime_close')
		assert app.handle_runtime_catalog_event(focus[0].action)
		assert app.show_runtime && !app.show_runtime_downloads
		parent := focus_targets(ui.screen(workbench_colors.paper, runtime_settings_view(&app, width)))
		assert parent.any(it.id == 'runtime_close')
	}
}

fn test_desktop_details_fit_compact_windows() ! {
	mut app := unsafe { workshop }
	app.environment_id = ''
	app.server_busy = false
	app.server_snapshot = host.ServerSnapshot{}
	app.select_server(host.RemoteServer{id: 'ab'.repeat(12), name: 'Fixture', ssh_host: 'fixture', auth_method: 'password'})
	for width in [488.0, 708.0, 1000.0] {
		ui.validate_element_tree(ui.screen(workbench_colors.paper, remote_servers_view(app, width)))!
		ui.validate_element_tree(ui.screen(workbench_colors.paper, runtime_settings_view(app, width)))!
	}
	for row in server_detail_view(app, 320) { assert row.frame.x + row.frame.width <= 320 }
	app.new_error = ''
	app.creating = false
	for row in new_project_view(app, 0, 488) {
		if row.id.ends_with('new_submit_container') { assert row.frame.y + row.frame.height < 660 }
	}
}

fn test_ssh_terminal_entry_requires_the_selected_connected_host() {
	server := host.RemoteServer{id: 'ab'.repeat(12), name: 'Terminal QA', ssh_host: 'fixture'}
	mut app := Workshop{remote_servers: [server]}
	app.load_server_form(server)
	assert !server_detail_view(&app, 320).any(it.id == 'server_terminal_open_container')
	app.server_snapshot = host.ServerSnapshot{server: server, server_id: server.id, connected: true, control_path: '/tmp/control', platform: 'linux-arm64'}
	rows := server_detail_view(&app, 320)
	$if macos {
		root := ui.screen(workbench_colors.paper, rows)
		assert menu_button_enabled(root, 'server_terminal_open')
		terminal := rows.filter(it.id == 'server_terminal_open_container')[0]
		title := rows.filter(it.id == 'server_detail_title')[0]
		notice := rows.filter(it.id == 'server_state')[0]
		assert terminal.frame.y == title.frame.y
		assert terminal.frame.x > title.frame.x + title.frame.width
		status := rows.filter(it.id == 'server_metrics_open_container')[0]
		assert terminal.frame.x + terminal.frame.width < status.frame.x
		assert status.frame.x + status.frame.width == 320
		assert terminal.frame.y + terminal.frame.height <= notice.frame.y
	} $else {
		assert !rows.any(it.id == 'server_terminal_open_container')
	}
	assert !server_detail_view(&app, 320, true).any(it.id == 'server_terminal_open_container')
	app.remote_host = 'changed'
	assert !server_detail_view(&app, 320).any(it.id == 'server_terminal_open_container')
}

fn test_server_form_swaps_connection_actions_and_places_runtime_shortcut_last() ! {
	server := host.RemoteServer{id: 'ab'.repeat(12), name: 'Fixture', ssh_host: 'fixture'}
	mut app := Workshop{remote_servers: [server]}
	app.load_server_form(server)
	for width in [320.0, 512.0] {
		app.server_snapshot = host.ServerSnapshot{server_id: server.id}
		offline := server_detail_view(&app, width)
		connect := failure_test_element(offline, 'server_connect_container')!
		assert !offline.any(it.id in ['server_disconnect_container', 'server_runtime_container'])
		assert connect.frame.y == failure_test_element(offline, 'server_save_container')!.frame.y

		app.server_snapshot = host.ServerSnapshot{server_id: server.id, busy: true}
		connecting := server_detail_view(&app, width)
		assert failure_test_element(connecting, 'server_disconnect_caption')!.text == '取消连接'
		assert !connecting.any(it.id in ['server_connect_container', 'server_runtime_container'])

		app.server_snapshot = host.ServerSnapshot{server: server, server_id: server.id, connected: true}
		online := server_detail_view(&app, width)
		root := ui.screen(workbench_colors.paper, online)
		ui.validate_element_tree(root)!
		assert !online.any(it.id == 'server_connect_container')
		assert failure_test_element(online, 'server_disconnect_caption')!.text == '断开连接'
		assert failure_test_element(online, 'server_disconnect_container')!.frame == connect.frame
		assert online.last().id == 'server_runtime_container'
		assert menu_button_enabled(root, 'server_runtime')
		assert focus_targets(root).last().id == 'server_runtime'

		app.remote_host = 'unsaved.example'
		dirty := ui.screen(workbench_colors.paper, server_detail_view(&app, width))
		assert menu_button_enabled(dirty, 'server_disconnect')
		assert !menu_button_enabled(dirty, 'server_runtime')
		assert !dirty.children.any(it.id == 'server_connect_container')
		app.load_server_form(server)
	}
}

fn test_leaving_new_project_does_not_disable_future_navigation() {
	mut app := unsafe { workshop }
	app.environment_id = ''
	app.creating = false
	app.server_busy = false
	app.server_snapshot = host.ServerSnapshot{}
	app.remote_snapshot = host.RemoteSnapshot{}
	app.new_project = true
	handle_event('server_home')
	assert !app.new_project && app.show_remote
	app.show_remote = false
	app.new_project = true
	workbench_physical_key(ui.KeyEvent{code: .escape})
	assert !app.new_project
}

fn test_sidebar_new_keeps_its_primary_color_and_preserves_an_open_draft() ! {
	mut app := unsafe { workshop }
	saved := *app
	defer {
		app.button_feedback.clear_active()
		unsafe { *app = saved }
	}
	unsafe { *app = Workshop{} }
	handle_workbench_input('new')
	assert app.new_project
	root := build_window()
	new_button := failure_test_element(root.children, 'new_container')!
	assert new_button.box.bg == workbench_colors.primary_background
	assert new_button.children.last().enabled
	assert !failure_test_element(root.children, 'import')!.enabled
	app.new_name = 'keep-my-draft'
	app.new_parent = '/tmp'
	app.new_template = 1
	handle_workbench_input('new')
	assert app.new_name == 'keep-my-draft' && app.new_parent == '/tmp' && app.new_template == 1
	app.creating = true
	assert !failure_test_element(build_window().children, 'new')!.enabled
	app.creating = false
	handle_event('new_cancel')
	assert !app.new_project
	assert failure_test_element(build_window().children, 'import')!.enabled
}

fn test_remote_server_and_runtime_target_states() ! {
	mut app := unsafe { workshop }
	saved := *app
	defer { unsafe { *app = saved } }
	app.environment_id = ''
	app.runtime_create_open = false
	app.server_worker = host.ServerWorker{}
	app.server_snapshot = host.ServerSnapshot{}
	app.server_busy = false
	app.remote_servers = []host.RemoteServer{}
	app.remote_id = ''
	ui.validate_element_tree(ui.screen(workbench_colors.paper, remote_servers_view(app, 700)))!
	app.select_server(host.RemoteServer{id: 'cd'.repeat(12), name: 'Linux', ssh_host: 'fixture'})
	rows := remote_servers_view(app, 700)
	assert !rows.any(it.id == 'remote_token' || it.id == 'remote_admin_port')
	ui.validate_element_tree(ui.screen(workbench_colors.paper, rows))!
	app.remote_auth = 'password'
	app.remote_password = 'ephemeral-test'
	app.server_command(.connect, '')
	command := <-app.server_worker.commands
	assert command.password == 'ephemeral-test'
	assert app.remote_password == ''
	app.server_busy = false
	app.remote_servers = [app.server_form()]
	app.runtime_server_id = app.remote_id
	ui.validate_element_tree(ui.screen(workbench_colors.paper, runtime_settings_view(app, 700)))!
	assert runtime_test_enabled(runtime_settings_view(app, 700), 'server_go_connect')!
	app.server_snapshot = host.ServerSnapshot{server: app.server_form(), server_id: app.remote_id, connected: true, platform: 'linux-arm64', root: '/home/fixture/.local/share/vhttpd-workbench'}
	assert runtime_test_enabled(runtime_settings_view(app, 700), 'server_install')!
	app.server_snapshot = host.ServerSnapshot{...app.server_snapshot, version: '0.1.0', runtimes: [host.RemoteRuntime{id: 'legacy', version: '0.1.0', path: '/fixture/runtime'}]}
	assert runtime_test_enabled(runtime_settings_view(app, 700), 'server_install')!
	assert runtime_test_enabled(runtime_settings_view(app, 700), 'runtime_create_open')!
	assert !menu_button_enabled(ui.screen(workbench_colors.paper, runtime_settings_view(app, 700)), 'server_create')
	handled := app.handle_server_event('runtime_create_open')
	assert handled
	assert app.runtime_create_open
	assert runtime_test_enabled(runtime_settings_view(app, 700), 'server_create')!
	ui.validate_element_tree(ui.screen(workbench_colors.paper, runtime_settings_view(app, 700)))!
	app.remote_servers = [host.RemoteServer{...app.remote_servers[0], ssh_host: 'changed-host'}]
	assert runtime_test_enabled(runtime_settings_view(app, 700), 'server_go_connect')!
	app.server_snapshot = host.ServerSnapshot{}
	app.remote_servers = []host.RemoteServer{}
	app.runtime_server_id = ''
	app.remote_server_id = ''
}

fn test_unknown_and_changed_host_fingerprint_screens() ! {
	mut app := unsafe { workshop }
	app.environment_id = ''
	app.remote_id = 'ab'.repeat(12)
	app.remote_host = 'test-host'
	app.remote_worker = host.RemoteWorker{}
	app.remote_snapshot = host.RemoteSnapshot{profile_id: app.remote_id, busy: true, host_key: host.RemoteHostKey{id: 'challenge', algorithm: 'ED25519', fingerprint: 'SHA256:fixture'}}
	app.remote_connected_form = app.remote_form()
	ui.validate_element_tree(ui.screen(workbench_colors.paper, remote_instances_view(app, 700)))!
	assert runtime_test_enabled(remote_instances_view(app, 700), 'remote_trust_host')!
	handle_event('remote_trust_host')
	command := <-app.remote_worker.commands
	assert command.action == .confirm_host_key && command.host_key_id == 'challenge'
	assert command.password == ''
	assert app.remote_snapshot.host_key.id == ''
	app.remote_snapshot = host.RemoteSnapshot{profile_id: app.remote_id, host_key_changed: true, host_key: host.RemoteHostKey{fingerprint: 'SHA256:changed'}}
	ui.validate_element_tree(ui.screen(workbench_colors.paper, remote_instances_view(app, 700)))!
	assert !runtime_test_enabled(remote_instances_view(app, 700), 'remote_open')!
	app.remote_snapshot = host.RemoteSnapshot{}
}

fn test_password_auth_form_and_ephemeral_connect_command() ! {
	mut app := unsafe { workshop }
	app.environment_id = ''
	app.remote_id = 'ab'.repeat(12)
	app.remote_worker = host.RemoteWorker{}
	app.remote_snapshot = host.RemoteSnapshot{}
	handle_event('remote_auth_password')
	assert app.remote_auth == 'password'
	rows := remote_instances_view(app, 700)
	ui.validate_element_tree(ui.screen(workbench_colors.paper, rows))!
	mut password_secure := false
	for row in rows {
		if row.id == 'remote_password' { password_secure = row.secure }
	}
	assert password_secure
	app.remote_password = 'ephemeral-fixture-secret'
	handle_event('remote_auth_password')
	assert app.remote_password == 'ephemeral-fixture-secret'
	app.send_remote(.connect)
	command := <-app.remote_worker.commands
	assert command.password == 'ephemeral-fixture-secret'
	assert command.profile.auth_method == 'password'
	assert app.remote_password == ''
	app.remote_snapshot = host.RemoteSnapshot{}
	app.remote_password = 'discard-fixture'
	handle_event('remote_auth_key')
	assert app.remote_auth == 'key' && app.remote_password == ''
}

fn test_host_refresh_loop_wakes_and_stops_without_ui2_timers() {
	stop := chan bool{cap: 1}
	wakes := chan bool{cap: 4}
	done := chan bool{cap: 1}
	spawn fn [stop, wakes, done] () {
		workbench_refresh_loop(stop, fn [wakes] () { wakes <- true })
		done <- true
	}()
	select {
		_ := <-wakes {}
		3 * time.second { assert false, 'host refresh loop did not wake' }
	}
	stop <- true
	select {
		_ := <-done {}
		3 * time.second { assert false, 'host refresh loop did not stop' }
	}
}

fn test_window_build_consumes_worker_status_on_ui_thread() ! {
	mut app := unsafe { workshop }
	app.environment_id = ''
	previous_worker := app.worker
	previous_snapshot := app.snapshot
	previous_sequence := app.sequence
	app.worker = host.Worker{}
	app.sequence = 0
	app.worker_started = true
	app.worker.snapshots <- host.Snapshot{sequence: 1, phase: .failed}
	defer {
		app.worker_started = false
		app.worker = previous_worker
		app.snapshot = previous_snapshot
		app.sequence = previous_sequence
	}
	ui.validate_element_tree(build_window())!
	assert app.snapshot.phase == .failed
}

fn test_shared_relay_screens_and_use_project_command() ! {
	mut app := unsafe { workshop }
	app.environment_id = ''
	app.show_shared_relays = true
	app.shared_relays = []host.SharedRelay{}
	app.projects = []host.Project{}
	ui.validate_element_tree(build_window())!
	handle_event('shared_new')
	app.shared_name = 'Hub'
	app.shared_url = 'ws://127.0.0.1:1234/vhttpd/relay'
	app.shared_token = 'private-token'
	app.shared_relays = [app.shared_form()]
	app.projects = [host.Project{ name: 'app', config_path: '/tmp/app/vhttpd.toml', workdir: '/tmp/app' }]
	app.selected = 0
	app.worker = host.Worker{}
	app.snapshot = host.Snapshot{ phase: .running }
	ui.validate_element_tree(build_window())!
	handle_event('shared_use')
	command := <-app.worker.commands
	assert command.action == .use_shared_relay
	assert command.shared_relay.token == 'private-token'
	app.shared_testing = true
	ui.validate_element_tree(build_window())!
	app.shared_testing = false
	app.show_shared_relays = false
}

fn test_empty_new_project_and_failure_screens_have_valid_element_trees() ! {
	mut app := unsafe { workshop }
	app.environment_id = ''
	app.projects = []host.Project{}
	ui.validate_element_tree(build_window())!
	app.new_project = true
	app.new_name = 'first-app'
	app.new_parent = '/tmp'
	for creating in [false, true] {
		app.creating = creating
		ui.validate_element_tree(build_window())!
	}
	app.creating = false
	app.new_error = '项目目录已经存在，请更换名称。'
	ui.validate_element_tree(build_window())!
	app.new_project = false
}

fn test_running_pending_and_offline_recovery_screens_can_refresh() ! {
	mut app := unsafe { workshop }
	app.environment_id = ''
	project := host.Project{ name: 'app', config_path: '/tmp/app/vhttpd.toml', workdir: '/tmp/app' }
	app.projects = [project]
	app.selected = 0
	for phase in [host.Phase.stopped, .starting, .running, .stopping, .failed] {
		app.snapshot = host.Snapshot{ phase: phase }
		for state in [host.ConfigState.unknown, .checking, .effective, .pending, .unavailable] {
			app.config_statuses[project.config_path] = host.ConfigStatus{ state: state, pending: state == .pending, recovery_available: true }
			ui.validate_element_tree(build_window())!
		}
	}
	app.show_config_diff = true
	ui.validate_element_tree(build_window())!
	app.show_config_diff = false
	app.show_history = true
	ui.validate_element_tree(build_window())!
	app.show_history = false
	app.show_rollback = true
	ui.validate_element_tree(build_window())!
	app.show_rollback = false
}

fn test_restart_returns_to_workbench_and_immediately_shows_progress() {
	mut app := unsafe { workshop }
	previous_confirmation := app.confirm_restart
	defer { app.confirm_restart = previous_confirmation }
	app.confirm_restart = fn (_ string, _ string) bool { return true }
	app.environment_id = ''
	app.worker = host.Worker{}
	app.snapshot = host.Snapshot{ phase: .running, pid: 1 }
	app.show_config_diff = true
	app.show_rollback = true
	app.show_history = true
	handle_event('apply_restart')
	assert app.restart_after
	assert app.snapshot.phase == .stopping
	assert !app.show_config_diff && !app.show_rollback && !app.show_history
	command := <-app.worker.commands
	assert command.action == .stop
}

fn test_status_copy_never_claims_unconfirmed_configuration_is_effective() {
	for phase in [host.Phase.stopped, .starting, .running, .stopping, .failed] {
		for state in [host.ConfigState.unknown, .checking, .effective, .pending, .unavailable] {
			_, _, tone := config_status_copy(host.Snapshot{ phase: phase }, host.ConfigStatus{ state: state, pending: state == .pending })
			assert (tone == 'good') == (phase == .running && state == .effective)
		}
	}
	// A failed check can retain earlier differences, but cannot confirm them.
	title, _, tone := config_status_copy(host.Snapshot{ phase: .running }, host.ConfigStatus{ state: .unavailable, pending: true })
	assert title == '生效状态未确认'
	assert tone == 'warning'
}

fn test_restart_stop_result_does_not_cancel_new_instance_browser_login() {
	mut app := unsafe { workshop }
	app.environment_id = ''
	app.projects = [host.Project{ name: 'restart', config_path: '/tmp/restart/vhttpd.toml', workdir: '/tmp/restart' }]
	app.selected = 0
	app.worker = host.Worker{}
	app.snapshot = host.Snapshot{ phase: .stopped, message: '实例已停止。' }
	app.restart_after = true
	app.request_open = false
	app.continue_lifecycle(app.snapshot)
	assert app.snapshot.phase == .starting
	assert app.request_open
	start := <-app.worker.commands
	assert start.action == .start
	app.continue_lifecycle(host.Snapshot{ phase: .starting, pid: 10 })
	assert app.request_open
	app.continue_lifecycle(host.Snapshot{ phase: .running, pid: 10 })
	assert !app.request_open
	open := <-app.worker.commands
	assert open.action == .open_admin
}

fn test_runtime_settings_disable_switches_while_project_runs_and_resume_missing_runtime() ! {
	mut app := unsafe { workshop }
	app.environment_id = ''
	defer {
		app.show_runtime = false
		app.runtime_checked = false
		app.runtime_busy = false
		app.runtime_resume_start = false
		app.runtime_info = host.RuntimeInfo{}
	}
	app.show_runtime = true
	app.runtime_checked = true
	app.runtime_info = host.RuntimeInfo{ path: '/missing/vhttpd', message: '运行包缺失' }
	app.binary = '/missing/vhttpd'
	app.snapshot = host.Snapshot{ phase: .stopped }
	app.projects = [host.Project{ name: 'pending', config_path: '/tmp/pending.toml', workdir: '/tmp' }]
	app.selected = 0
	app.worker = host.Worker{}
	app.launch()
	assert app.show_runtime && app.runtime_resume_start
	assert app.snapshot.phase != .starting
	ui.validate_element_tree(build_window())!
	app.runtime_results <- RuntimeResult{ path: '/installed/vhttpd', select_path: true, downloaded: true, info: host.RuntimeInfo{ path: '/installed/vhttpd', version: '0.1.0', ready: true, source: '已下载' } }
	app.poll_runtime()
	selected := <-app.worker.commands
	assert selected.action == .select_project
	command := <-app.worker.commands
	assert command.action == .start && command.binary == '/installed/vhttpd'
	assert app.request_open && !app.show_runtime
	app.snapshot = host.Snapshot{ phase: .running, pid: 123 }
	rows := runtime_settings_view(app, 700)
	assert !runtime_test_enabled(rows, 'runtime_download')!
	assert !runtime_test_enabled(rows, 'binary')!
	app.runtime_busy = true
	app.new_project = false
	app.show_new_project()
	assert !app.new_project && app.show_runtime
	app.runtime_results <- RuntimeResult{ error: 'SHA256 不一致，未安装。' }
	app.poll_runtime()
	assert app.binary == '/installed/vhttpd' && app.runtime_info.ready
	assert app.runtime_error && !app.runtime_busy
}

fn runtime_test_enabled(elements []ui.Element, id string) !bool {
	for element in elements {
		if element.id == id { return element.enabled }
		if element.children.len > 0 {
			enabled := runtime_test_enabled(element.children, id) or { continue }
			return enabled
		}
	}
	return error('element not found: ' + id)
}

fn test_remote_instance_form_and_navigation_are_valid() ! {
	mut app := unsafe { workshop }
	app.environment_id = ''
	app.show_remote = true
	app.remote_id = 'ab'.repeat(12)
	app.remote_admin_port = '2018'
	app.remote_profiles = [host.RemoteProfile{id: app.remote_id, name: '测试实例', ssh_host: 'dev-server', token: 'private'}]
	for connected in [false, true] {
		app.remote_snapshot = host.RemoteSnapshot{profile_id: app.remote_id, connected: connected, instance: host.RemoteInstance{version: 'test', ready: connected, manual_restart: true}}
		ui.validate_element_tree(build_window())!
	}
	app.remote_name = '测试实例'
	app.remote_host = 'dev-server'
	app.remote_token = 'private'
	app.remote_connected_form = app.remote_form()
	assert runtime_test_enabled(remote_instances_view(app, 700), 'remote_open')!
	app.remote_host = 'another-server'
	assert !runtime_test_enabled(remote_instances_view(app, 700), 'remote_open')!
	assert !runtime_test_enabled(remote_instances_view(app, 700), 'remote_restart')!
	app.remote_worker = host.RemoteWorker{}
	app.send_remote(.connect)
	command := <-app.remote_worker.commands
	assert command.action == .connect && command.profile.ssh_host == 'another-server'
	assert command.sequence == app.remote_sequence && app.remote_snapshot.busy
	app.remote_snapshot = host.RemoteSnapshot{busy: true, message: '正在重启…'}
	ui.validate_element_tree(build_window())!
	handle_event('runtime')
	assert !app.show_remote
	app.show_runtime = false
	app.show_remote = true
	handle_event('shared_relays')
	assert !app.show_remote
	app.show_shared_relays = false
	app.show_remote = false
}

fn test_environment_project_isolation_and_actions_follow_the_selected_host() ! {
	mut app := &Workshop{}
	a := host.RemoteServer{id: 'server-a', name: 'A', ssh_host: 'a.example', ssh_user: 'alice'}
	b := host.RemoteServer{id: 'server-b', name: 'B', ssh_host: 'b.example', ssh_user: 'bob'}
	app.remote_servers = [a, b]
	app.remote_profiles = [
		host.RemoteProfile{id: 'a1', server_id: a.id, name: 'API A', ssh_host: 'old.example', token: 'private-a'},
		host.RemoteProfile{id: 'a2', server_id: a.id, name: 'Web A'},
		host.RemoteProfile{id: 'b1', server_id: b.id, name: 'API B'},
		host.RemoteProfile{id: 'legacy', name: 'Existing SSH', ssh_host: 'legacy.example'},
	]
	app.snapshot = host.Snapshot{pid: 123, phase: .running}
	app.selected = 2
	app.open_environment_projects(a.id)
	assert app.environment_profiles().map(it.id) == ['a1', 'a2']
	assert app.remote_host == 'a.example' && app.remote_server_id == a.id
	assert app.remote_token == 'private-a'
	assert app.show_remote && !app.show_servers
	// Navigation must not stop the local process or silently select a local project.
	assert app.snapshot.pid == 123 && app.selected == 2
	app.handle_environment_event('new')
	assert app.show_runtime && !app.new_project
	assert app.runtime_server_id == a.id && app.server_form() == a
	app.handle_server_event('runtime_target_' + b.id)
	assert app.environment_id == b.id && app.server_form() == b
	assert app.environment_profiles().map(it.id) == ['b1']
	app.handle_remote_event('remote_select_a2')
	assert app.environment_id == a.id && app.remote_id == 'a2' && app.show_remote
	assert app.handle_environment_event('stop')
	assert app.snapshot.pid == 123
	app.open_environment_projects('')
	assert app.environment_profiles().len == 0 && !app.show_remote && app.runtime_server_id == ''
	assert app.snapshot.pid == 123 && app.selected == 2
	app.open_environment_projects('profile:legacy')
	assert app.environment_profiles().map(it.id) == ['legacy']
	// Removing a server record must not hide its retained instance connections.
	app.remote_servers = []host.RemoteServer{}
	assert app.environment_choices().any(it.id == a.id)
	app.open_environment_projects(a.id)
	assert app.environment_profiles().len == 2
}

fn test_environment_and_remote_tunnel_summary_layouts() ! {
	mut app := &Workshop{}
	app.remote_servers = [host.RemoteServer{id: 'a', name: 'Same', ssh_host: 'a.example'}, host.RemoteServer{id: 'b', name: 'Same', ssh_host: 'b.example'}]
	app.remote_profiles = [host.RemoteProfile{id: 'project-a', server_id: 'a', name: 'Remote project', ssh_host: 'a.example', token: 'must-not-appear'}]
	app.open_environment_projects('a')
	app.remote_snapshot = host.RemoteSnapshot{profile_id: 'project-a', connected: true, admin_url: 'http://127.0.0.1:54321/admin/ui/', instance: host.RemoteInstance{version: '0.1.0', platform: 'linux-amd64', ready: true}}
	app.remote_connected_form = app.remote_form()
	choices := app.environment_choices()
	assert choices[1].title != choices[2].title
	assert app.environment_version_label() == '远端 vhttpd 0.1.0'
	for width in [320.0, 510.0] {
		ui.validate_element_tree(ui.screen(workbench_colors.paper, remote_instances_view(app, width)))!
		ui.validate_element_tree(ui.screen(workbench_colors.paper, [app.environment_selector()]))!
	}
	app.set_environment('b')
	assert app.environment_version_label() == '远端 · 未连接'
}

fn test_full_window_environment_navigation_has_unique_control_ids() ! {
	mut app := unsafe { workshop }
	app.worker_started = false
	app.creating = false
	app.new_project = false
	app.runtime_busy = false
	app.server_busy = false
	app.server_snapshot = host.ServerSnapshot{}
	app.remote_snapshot = host.RemoteSnapshot{}
	app.snapshot = host.Snapshot{}
	app.remote_servers = [host.RemoteServer{id: 'environment-a', name: 'A', ssh_host: 'a.example'}, host.RemoteServer{id: 'environment-b', name: 'B', ssh_host: 'b.example'}]
	app.remote_profiles = [host.RemoteProfile{id: 'project-a', server_id: 'environment-a', name: 'API A', ssh_host: 'a.example'}, host.RemoteProfile{id: 'project-b', server_id: 'environment-b', name: 'API B', ssh_host: 'b.example'}]
	for environment in ['', 'environment-a', 'environment-b'] {
		app.open_environment_projects(environment)
		ui.validate_element_tree(build_window())!
		app.environment_menu = ui.DropdownMenuState{open: true}
		ui.validate_element_tree(ui.dropdown_menu(ui.DropdownMenuConfig{id: 'environment_menu', state: app.environment_menu, items: app.environment_menu_items(), anchor: ui.rect(16, 82, 180, 34), window: ui.rect(0, 0, 980, 740), width: 260})!)!
		step := ui.dropdown_menu_update('environment_menu', app.environment_menu_items(), app.environment_menu, ui.dropdown_menu_item_action('environment_menu', [1])) or { return error('environment selection not handled') }
		app.apply_environment_menu(step)
		assert app.environment_id == 'environment-a' && !app.environment_menu.open
		app.open_environment_projects(environment)
		if environment != '' {
			assert app.handle_environment_event('remote_create_project')
			assert app.show_runtime && app.runtime_server_id == environment
			ui.validate_element_tree(build_window())!
			app.show_runtime = false
			app.show_remote = true
			app.show_servers = true
			ui.validate_element_tree(build_window())!
		}
	}
	app.open_environment_projects('')
}

fn test_server_completion_refreshes_projects_even_when_creation_failed() ! {
	old := os.getenv_opt('VHTTPD_DESKTOP_DATA_DIR')
	dir := os.join_path(os.temp_dir(), 'vhttpd-project-refresh-${time.now().unix_micro()}')
	os.mkdir_all(dir)!
	os.setenv('VHTTPD_DESKTOP_DATA_DIR', dir, true)
	defer {
		if value := old { os.setenv('VHTTPD_DESKTOP_DATA_DIR', value, true) } else { os.unsetenv('VHTTPD_DESKTOP_DATA_DIR') }
		os.rmdir_all(dir) or {}
	}
	mut app := &Workshop{}
	app.environment_id = 'server-a'
	app.server_sequence = 3
	app.server_busy = true
	app.server_snapshot = host.ServerSnapshot{sequence: 3, busy: true, connected: true, server_id: 'server-a'}
	profile := host.RemoteProfile{id: 'ab'.repeat(12), server_id: 'server-a', name: 'hello-vjsx', ssh_host: 'fixture', token: 'fixture-only'}
	host.save_remote_profiles([profile])!
	// The remote command can fail after persisting a retryable instance locally.
	app.server_worker.snapshots <- host.ServerSnapshot{sequence: 3, connected: true, server_id: 'server-a', error: true, message: 'creation failed'}
	app.poll_server()
	assert !app.server_busy
	assert app.environment_profiles().map(it.id) == [profile.id]
	assert app.server_snapshot.error
	// A read error must preserve visible projects and expose an error state.
	os.write_file(os.join_path(dir, 'remote-instances.json'), '{invalid')!
	app.reload_remote_profiles()
	assert app.remote_profiles_error != ''
	assert app.environment_profiles().len == 1
	os.write_file(os.join_path(dir, 'remote-instances.json'), json.encode([profile]))!
	app.reload_remote_profiles()
	assert app.remote_profiles_error == ''
}

fn test_remote_project_connect_discovers_credentials_and_reuses_server_session() ! {
	old := os.getenv_opt('VHTTPD_DESKTOP_DATA_DIR')
	dir := os.join_path(os.temp_dir(), 'vhttpd-connect-sync-${time.now().unix_micro()}')
	os.mkdir_all(dir)!
	os.setenv('VHTTPD_DESKTOP_DATA_DIR', dir, true)
	defer {
		if value := old { os.setenv('VHTTPD_DESKTOP_DATA_DIR', value, true) } else { os.unsetenv('VHTTPD_DESKTOP_DATA_DIR') }
		os.rmdir_all(dir) or {}
	}
	server := host.RemoteServer{id: 'ab'.repeat(12), name: 'Server', ssh_host: 'fixture', auth_method: 'password'}
	cached := host.RemoteProfile{id: 'cd'.repeat(12), server_id: server.id, name: 'App', ssh_host: server.ssh_host, auth_method: 'password', token: 'stale-cache'}
	mut app := &Workshop{}
	app.remote_servers = [server]
	app.remote_profiles = [cached]
	app.select_remote_profile(cached)
	app.remote_password = 'session-only-password'
	app.connect_remote_project(cached)
	command := <-app.server_worker.commands
	assert command.action == .connect && command.server.id == server.id
	assert command.password == 'session-only-password'
	assert app.remote_password == '' && app.remote_pending_connect == cached.id
	app.server_worker.snapshots <- host.ServerSnapshot{sequence: command.sequence, server: server, server_id: server.id, busy: true, host_key: host.RemoteHostKey{id: 'first-host', fingerprint: 'SHA256:fixture'}}
	app.poll_server()
	assert app.show_servers && app.remote_pending_connect == cached.id
	assert app.server_snapshot.host_key.id == 'first-host'
	discovered := host.RemoteProfile{...cached, token: 'actual-remote-token', config_path: '/remote/app/vhttpd.toml'}
	host.save_remote_profiles([discovered])!
	app.server_worker.snapshots <- host.ServerSnapshot{sequence: command.sequence, server: server, server_id: server.id, connected: true, control_path: '/fixture/control', discovery_revision: 1, projects: [discovered]}
	app.poll_server()
	connect := <-app.remote_worker.commands
	assert connect.action == .connect && connect.profile.token == discovered.token
	assert connect.profile.config_path == discovered.config_path
	assert connect.control_path == '/fixture/control' && connect.password == ''
	assert app.remote_pending_connect == ''
}

fn failure_test_element(elements []ui.Element, id string) !ui.Element {
	for element in elements {
		if element.id == id { return element }
		if element.children.len > 0 {
			found := failure_test_element(element.children, id) or { continue }
			return found
		}
	}
	return error('missing failure-state element: ' + id)
}

fn test_workspace_overview_keeps_feedback_with_lifecycle_actions_and_groups_application_details() ! {
	previous_language := workbench_language
	defer { workbench_language = previous_language }
	data := host.RuntimeWorkspace{known: true, checked_at: '18:56:04'}
	for language in ['zh-CN', 'en'] {
		workbench_language = language
		for remote in [false, true] {
			for width in [370.0, 708.0] {
				for message in ['', 'Lifecycle status details', '连接正常，整个项目配置已生效。'] {
					if !remote && message == '连接正常，整个项目配置已生效。' { continue }
					app := Workshop{notice: message, remote_snapshot: host.RemoteSnapshot{message: message}}
					rows := workspace_environment_details(&app, data, width, 382, remote)
					root := workbench_text_layout(localize_element(workbench_font_layout(ui.screen(workbench_colors.paper, rows))))
					ui.validate_element_tree(root)!
					hint := failure_test_element(root.children, 'workspace_lifecycle_hint')!
					card := failure_test_element(root.children, 'workspace_environment_details')!
					process := failure_test_element(card.children, 'workspace_process')!
					count := failure_test_element(card.children, 'workspace_app_count')!
					action := failure_test_element(card.children, 'workspace_go_applications_container')!
					divider := failure_test_element(root.children, 'workspace_removal_divider')!
					remove := failure_test_element(root.children, 'workspace_remove_environment_container')!
					assert hint.frame.y + hint.frame.height < card.frame.y
					assert process.frame.y + process.frame.height <= count.frame.y
					assert action.frame.x + action.frame.width < card.frame.width
					assert action.frame.y + action.frame.height < card.frame.height
					if width == 370 {
						assert action.frame.y >= count.frame.y + count.frame.height
					} else {
						assert count.frame.x + count.frame.width < action.frame.x
					}
					assert card.frame.y + card.frame.height < divider.frame.y
					assert divider.frame.y < remove.frame.y
					assert root.children.any(it.id == 'workspace_message') == (message == 'Lifecycle status details')
					if message == 'Lifecycle status details' {
						detail := failure_test_element(root.children, 'workspace_message')!
						assert detail.frame.y >= hint.frame.y + hint.frame.height
						assert detail.frame.y + detail.frame.height < card.frame.y
					}
				}
			}
		}
	}
}

fn test_registered_remote_instance_groups_actions_and_keeps_removal_below_the_config() ! {
	server := host.RemoteServer{id: 'ab'.repeat(12), name: 'Fixture', ssh_host: 'fixture', auth_method: 'password'}
	root_dir := '/remote/.local/share/vhttpd-workbench'
	profile := host.RemoteProfile{id: 'cd'.repeat(12), server_id: server.id, name: 'bodytest',
		config_path: root_dir + '/instances/bodytest/vhttpd.toml', runtime_id: 'fixture-runtime'}
	mut app := Workshop{remote_servers: [server], remote_profiles: [profile]}
	app.select_remote_profile(profile)
	opened := app.handle_remote_event('remote_instances')
	assert opened
	for width in [360.0, 708.0] {
		for connected in [false, true] {
			app.server_snapshot = host.ServerSnapshot{server_id: server.id, server: server, root: root_dir,
				connected: connected, control_path: if connected { '/tmp/fixture-control' } else { '' }}
			root := ui.screen(workbench_colors.paper, remote_instances_view(&app, width))
			ui.validate_element_tree(root)!
			assert !root.children.any(it.id in ['remote_new_container', 'remote_create_project_container'])
			connect_id := if connected { 'remote_open' } else { 'remote_connect' }
			connect := failure_test_element(root.children, connect_id + '_container')!
			start := failure_test_element(root.children, 'remote_start_container')!
			edit := failure_test_element(root.children, 'remote_edit_container')!
			path := failure_test_element(root.children, 'remote_existing_source')!
			divider := failure_test_element(root.children, 'remote_existing_removal_divider')!
			remove := failure_test_element(root.children, 'workspace_remove_environment_container')!
			assert menu_button_enabled(root, connect_id)
			assert menu_button_enabled(root, 'remote_start') == connected
			assert menu_button_enabled(root, 'workspace_remove_environment') == connected
			assert (if connected { start.frame.x } else { connect.frame.x }) == 0
			assert root.children.any(it.id == 'remote_password') == !connected
			assert path.text.replace('\n', '') == profile.config_path
			for action in [connect, start, edit] {
				assert action.frame.x + action.frame.width <= width
				assert action.frame.y + action.frame.height < path.frame.y
			}
			if width == 708 {
				assert start.frame.y == connect.frame.y && connect.frame.y == edit.frame.y
			} else {
				assert start.frame.y != edit.frame.y
			}
			assert path.frame.y + path.frame.height < divider.frame.y && divider.frame.y < remove.frame.y
			edited := app.handle_remote_event('remote_edit')
			assert edited
			assert app.remote_connection_edit_active()
			modal := remote_connection_edit_view(&app, ui.rect(0, 0, width + 272, 660))!
			mut content := remote_instances_view(&app, width)
			content << modal
			ui.validate_element_tree(ui.screen(workbench_colors.paper, content))!
			closed := app.handle_remote_event('remote_edit_cancel')
			assert closed
		}
	}
}

fn test_remote_failed_startup_has_persistent_failure_and_recovery_actions() ! {
	mut app := &Workshop{}
	profile := host.RemoteProfile{id: 'ab'.repeat(12), server_id: 'server', name: 'Test', ssh_host: 'fixture', token: 'not-rendered'}
	app.remote_profiles = [profile]
	app.select_remote_profile(profile)
	app.remote_connected_form = app.remote_form()
	for reported_ready in [false, true] {
		app.remote_snapshot = host.RemoteSnapshot{profile_id: profile.id, connected: true,
			config_status: host.ConfigStatus{state: .effective},
			instance: host.RemoteInstance{ready: reported_ready, manual_restart: true, operation: host.RemoteOperation{state: 'failed', error: 'executor_warmup_failed'}},
			message: '执行器初始化失败。请修复配置、发布后重试。'}
		rows := remote_instance_summary(app, 700, 0)
		ui.validate_element_tree(ui.screen(workbench_colors.paper, rows))!
		title := failure_test_element(rows, 'remote_state_summary_title')!
		assert title.text == '重启失败 · 需修复配置'
		assert title.text_style.color == workbench_colors.danger
		assert failure_test_element(rows, 'remote_open_caption')!.text == '打开 Admin UI 修复配置'
		assert failure_test_element(rows, 'remote_restart_caption')!.text == '修复后重试重启'
		assert runtime_test_enabled(rows, 'remote_open')! && runtime_test_enabled(rows, 'remote_restart')!
	}
	app.remote_snapshot = host.RemoteSnapshot{profile_id: profile.id, connected: true, config_status: host.ConfigStatus{state: .effective}, instance: host.RemoteInstance{ready: true, manual_restart: true, operation: host.RemoteOperation{state: 'completed'}}}
	assert failure_test_element(remote_instance_summary(app, 700, 0), 'remote_state_summary_title')!.text == '已连接 · 业务就绪'
}

fn test_remote_runtime_selection_is_explicit_and_does_not_rebind_instances() ! {
	mut app := unsafe { workshop }
	old_state := app.server_snapshot
	defer { app.server_snapshot = old_state; app.server_runtime_selection = '' }
	app.server_busy = false
	app.server_snapshot = host.ServerSnapshot{server: app.server_form(), server_id: app.remote_id, connected: true, version: '0.1.0', runtimes: [host.RemoteRuntime{id: 'legacy', version: '0.1.0'}, host.RemoteRuntime{id: 'sha256-' + 'ab'.repeat(32), version: '0.1.1'}]}
	app.server_runtime_selection = ''
	assert app.selected_server_runtime() == ''
	app.handle_server_event('server_runtime_choice_legacy')
	assert app.selected_server_runtime() == 'legacy'
	app.server_worker = host.ServerWorker{}
	app.open_runtime_create()
	app.handle_server_event('server_runtime_choice_' + app.server_snapshot.runtimes[1].id)
	app.server_command(.create, '')
	command := <-app.server_worker.commands
	assert command.runtime_id == app.server_snapshot.runtimes[1].id
	app.server_busy = false
	app.handle_server_event('runtime_create_back')
	assert app.selected_server_runtime() == 'legacy'
	app.server_runtime_selection = 'missing'
	assert app.selected_server_runtime() == ''
	for width in [360.0, 700.0] { ui.validate_element_tree(ui.screen(workbench_colors.paper, runtime_remote_view(app, width)))! }
}

fn test_runtime_upgrade_controls_and_recovery_states() ! {
 mut app := unsafe { workshop }
 previous := app.server_snapshot
 defer { app.server_snapshot = previous; app.server_upgrade_project = ''; app.server_runtime_selection = '' }
 app.server_busy = false
 app.remote_id = 'ab'.repeat(12)
 app.runtime_server_id = app.remote_id
 app.remote_name = 'fixture'
 app.remote_host = 'fixture'
 project := host.RemoteProfile{id:'cd'.repeat(12), server_id:app.remote_id, name:'app', runtime_id:'legacy', config_path:'/fixture/instances/app/vhttpd.toml'}
 target := 'sha256-' + 'ab'.repeat(32)
 app.server_snapshot = host.ServerSnapshot{server:app.server_form(),server_id:app.remote_id,connected:true,root:'/fixture',version:'0.1.0',runtimes:[host.RemoteRuntime{id:'legacy',version:'0.1.0'},host.RemoteRuntime{id:target,version:'0.2.0'}],projects:[project]}
 app.server_upgrade_project = project.id
 app.server_runtime_selection = 'legacy'
 assert !app.can_upgrade_selected_project()
 app.server_runtime_selection = target
 assert app.can_upgrade_selected_project()
 operation := host.RemoteRuntimeUpgrade{id:'ef'.repeat(12),config_path:project.config_path,phase:'starting'}
 app.server_snapshot = host.ServerSnapshot{...app.server_snapshot,upgrades:[operation]}
 assert !app.can_upgrade_selected_project()
 assert host.upgrade_phase_title(operation).contains('检查生效')
 for phase in ['completed','rolled_back','rollback_failed'] {
  status := host.RemoteRuntimeUpgrade{...operation,phase:phase,error:if phase == 'rolled_back' { 'new_process_exited' } else { '' }}
  app.server_snapshot = host.ServerSnapshot{...app.server_snapshot,upgrades:[status]}
  for width in [360.0,700.0] { ui.validate_element_tree(ui.screen(workbench_colors.paper,runtime_remote_view(app,width)))! }
 }
 assert host.upgrade_phase_title(host.RemoteRuntimeUpgrade{phase:'rolled_back'}).contains('原版本已恢复')
 assert host.upgrade_phase_title(host.RemoteRuntimeUpgrade{phase:'rollback_failed'}).contains('需要处理')
}

fn test_runtime_binding_refresh_does_not_require_ssh_reauthentication() {
 before := host.RemoteProfile{id:'ab'.repeat(12),server_id:'cd'.repeat(12),ssh_host:'fixture',token:'fixture-only',runtime_id:'legacy',runtime_path:'/fixture/runtime/vhttpd'}
 after := host.RemoteProfile{...before,runtime_id:'sha256-' + 'ab'.repeat(32),runtime_path:'/fixture/runtimes/new/vhttpd'}
 assert same_remote_connection(before,after)
 assert !same_remote_connection(before,host.RemoteProfile{...after,token:'changed'})
 assert !same_remote_connection(before,host.RemoteProfile{...after,admin_port:2020})
}

fn test_application_deployment_preview_is_bound_to_selected_target_and_status_disables_commit() ! {
 mut app := unsafe { workshop }
 original_projects := app.projects.clone(); original_profiles := app.remote_profiles.clone()
 defer { app.projects=original_projects; app.remote_profiles=original_profiles; app.server_snapshot=host.ServerSnapshot{}; app.show_deployment=false }
 app.projects=[host.Project{name:'local app',config_path:'/local/vhttpd.toml',workdir:'/local'}]
 app.deployment_local=0; app.deployment_remote='a'.repeat(24); app.server_busy=false
 app.remote_profiles=[host.RemoteProfile{id:app.deployment_remote,server_id:'b'.repeat(24),name:'test instance',ssh_host:'fixture',token:'do-not-render',config_path:'/server/instances/test/vhttpd.toml'}]
 app.server_snapshot=host.ServerSnapshot{connected:true,server_id:'b'.repeat(24),deployment_preview:host.ApplicationDeploymentPreview{id:'c'.repeat(24),config_path:'/server/instances/test/vhttpd.toml',files:[]}}
 for width in [360.0,488.0,708.0] {
  tree := ui.screen(workbench_colors.paper,application_deployment_view(app,width))
  ui.validate_element_tree(tree)!
  assert focus_targets(tree).any(it.id=='deploy_commit')
 }
 app.server_snapshot=host.ServerSnapshot{...app.server_snapshot,deployments:[host.ApplicationDeploymentStatus{id:'c'.repeat(24),config_path:'/server/instances/test/vhttpd.toml',phase:'starting'}]}
 assert !focus_targets(ui.screen(workbench_colors.paper,application_deployment_view(app,488))).any(it.id=='deploy_commit')
 app.server_snapshot=host.ServerSnapshot{...app.server_snapshot,deployments:[],deployment_preview:host.ApplicationDeploymentPreview{id:'c'.repeat(24),config_path:'/other/instance.toml'}}
 assert !focus_targets(ui.screen(workbench_colors.paper,application_deployment_view(app,488))).any(it.id=='deploy_commit')
}

fn test_stopped_managed_remote_has_start_action_without_admin_connection() ! {
 mut app := unsafe { workshop }
 server := host.RemoteServer{id:'ab'.repeat(12), name:'Linux', ssh_host:'fixture'}
 profile := host.RemoteProfile{id:'cd'.repeat(12), server_id:server.id, name:'bodytest', ssh_host:'fixture', token:'fixture-private', runtime_id:'legacy', config_path:'/remote/instances/bodytest/vhttpd.toml'}
 app.server_worker = host.ServerWorker{}
 app.remote_profiles = [profile]
 app.remote_servers = [server]
 app.server_snapshot = host.ServerSnapshot{server:server, server_id:server.id, connected:true, control_path:'/fixture/control', root:'/remote'}
 app.server_busy = false
 app.select_remote_profile(profile)
 app.remote_snapshot = host.RemoteSnapshot{}
 app.remote_edit_connection = false
 assert app.can_start_remote_project()
 for width in [320.0,700.0] {
  rows := remote_instances_view(app,width)
  assert runtime_test_enabled(rows,'remote_start')!
  ui.validate_element_tree(ui.screen(workbench_colors.paper,rows))!
 }
 app.handle_remote_event('remote_start')
 command := <-app.server_worker.commands
 assert command.action == .start && command.project_id == profile.id
 assert command.password == '' && app.server_busy
 app.server_busy = false
 app.server_snapshot = host.ServerSnapshot{}
 assert !app.can_start_remote_project()
 assert !runtime_test_enabled(remote_instances_view(app,700),'remote_start')!
 assert runtime_test_enabled(remote_instances_view(app,700),'remote_connect')!
 app.remote_profiles = []host.RemoteProfile{}
 app.remote_servers = []host.RemoteServer{}
 app.remote_id = ''
}

// Native-feel navigation, responsive rows and configuration state regressions.
fn test_keyboard_reaches_navigation_selectors_and_readonly_content() {
	root := ui.screen(workbench_colors.paper, [
		ui.view('workbench_sidebar', ui.rect(0, 0, 200, 500), ui.BoxStyle{}, [button('project_0', '项目', 0, 0, 180, false, true), button('project_1', '第二个项目', 0, 40, 180, false, true)]),
		ui.scroll('form', ui.rect(220, 0, 500, 500), workbench_colors.paper, [
			form_select('application', '应用', ['应用'], ui.rect(0, 20, 200, 36), true),
			ui.Element{...workspace_text('connection', 'readonly', 70, 300, 100), readonly: true},
			ui.Element{...button('hidden', 'Hidden', 0, 180, 100, false, true), hidden: true},
			button('disabled', 'Disabled', 0, 220, 100, false, false),
			button('back', 'Back', 0, 260, 100, false, true),
		])])
	targets := focus_targets(root)
	assert targets.map(it.id) == ['project_0', 'application', 'connection', 'back']
	assert (next_focus_target(targets, 'application', false) or { panic('missing readonly') }).id == 'connection'
	assert (next_focus_target(targets, 'connection', true) or { panic('missing select') }).id == 'application'
	assert (next_focus_target(targets, 'project_0', true) or { panic('missing wrap') }).id == 'back'
	assert targets[2].kind == .text_area && targets[2].scroll == 'form'
}

fn test_selection_arrows_stay_in_the_current_group_and_never_edit_fields() ! {
	tabs := workbench_text_layout(workbench_font_layout(workspace_tabs(.environment, 420)!))
	assert tabs.frame.height == ui.tab_bar_height(.pill, .medium)
	tab_targets := all_focus_targets(tabs)
	assert tab_targets.len == 5
	assert tab_targets[0].selected
	assert tab_targets.filter(it.selected).len == 1
	assert tab_targets.last().frame.x + tab_targets.last().frame.width <= 420
	environment := tab_targets[0].id
	targets := all_focus_targets(ui.screen(workbench_colors.paper, [
		tabs,
		button('project_0', 'One', 0, 160, 90, false, true),
		button('project_1', 'Two', 0, 200, 90, false, true),
		input('name', '', '', 0, 240, 100, true),
	]))
	assert (next_selection_target(targets, environment, .right) or { panic('missing tab') }).action == 'workspace_tab_applications'
	assert (next_selection_target(targets, 'project_0', .down) or { panic('missing project') }).id == 'project_1'
	assert (next_selection_target(targets, 'project_1', .down) or { panic('missing boundary') }).id == 'project_1'
	assert next_selection_target(targets, 'name', .left) == none
	assert next_selection_target(targets, environment, .down) == none
}

fn test_template_group_keeps_selection_keyboard_access_and_busy_guard() ! {
	choices := new_template_choices(&Workshop{new_template: 2}, ui.rect(0, 0, 480, 171))!
	targets := all_focus_targets(choices)
	assert targets.map(it.action) == ['new_template_0', 'new_template_1', 'new_template_2']
	assert focus_targets(choices).map(it.action) == ['new_template_2']
	assert (next_selection_target(targets, targets[2].id, .up) or { panic('missing template') }).action == 'new_template_1'
	busy := new_template_choices(&Workshop{new_template: 2, creating: true}, choices.frame)!
	assert all_focus_targets(busy).len == 0
}

fn test_new_project_uses_equal_step_gaps_and_separates_footer_buttons() ! {
	for width in [488.0, 708.0] {
		for creating in [false, true] {
			rows := new_project_view(&Workshop{new_template: 2, creating: creating}, 0, width)
			root := ui.screen(workbench_colors.paper, rows)
			ui.validate_element_tree(root)!
			group := rows.filter(it.id == 'new_template_group')[0]
			step_two := rows.filter(it.id == 'new_name_label')[0]
			step_three := rows.filter(it.id == 'new_parent_label')[0]
			name := rows.filter(it.id == 'new_name')[0]
			first_gap := step_two.frame.y - group.frame.y - group.frame.height
			second_gap := step_three.frame.y - name.frame.y - name.frame.height
			assert math.abs(first_gap - second_gap) < 0.01
			note := rows.filter(it.id == if creating { 'new_message' } else { 'new_keyboard_help' })[0]
			cancel := rows.filter(it.id == 'new_cancel_container')[0]
			submit := rows.filter(it.id == 'new_submit_container')[0]
			assert submit.frame.y == cancel.frame.y
			assert submit.frame.y - note.frame.y - note.frame.height >= 14
		}
	}
}

fn test_ssh_auth_choices_keep_existing_actions_and_one_keyboard_stop() ! {
	for id in ['server_auth_choices', 'remote_auth_choices'] {
		actions := if id == 'server_auth_choices' {
			['server_key', 'server_password_mode']
		} else {
			['remote_auth_key', 'remote_auth_password']
		}
		frame := ui.rect(0, 0, 320, 36)
		group := ssh_auth_choices(id, frame, 'key', true, actions[0], actions[1])!
		targets := all_focus_targets(group)
		assert targets.map(it.action) == actions
		assert focus_targets(group).map(it.action) == [actions[0]]
		assert targets[0].frame.y == targets[1].frame.y
		assert (next_selection_target(targets, targets[0].id, .right) or { return error('missing password choice') }).action == actions[1]
		password := ssh_auth_choices(id, frame, 'password', true, actions[0], actions[1])!
		assert focus_targets(password).map(it.action) == [actions[1]]
		busy := ssh_auth_choices(id, frame, 'password', false, actions[0], actions[1])!
		assert all_focus_targets(busy).len == 0
	}
}

fn test_relay_protocol_radio_preserves_actions_and_busy_state() {
	mut app := Workshop{shared_id: 'fixture', shared_protocol: 'websocket'}
	root := ui.screen(workbench_colors.paper, shared_relay_detail(&app, 320))
	protocols := all_focus_targets(root).filter(it.id.starts_with('shared_protocol_choices:'))
	assert protocols.map(it.action) == ['shared_protocol_native', 'shared_protocol_websocket']
	assert protocols[1].selected
	assert protocols[0].frame.y == protocols[1].frame.y
	app.shared_testing = true
	busy := ui.screen(workbench_colors.paper, shared_relay_detail(&app, 320))
	assert all_focus_targets(busy).all(!it.id.starts_with('shared_protocol_choices:'))
}

fn test_log_source_tabs_preserve_scope_and_request_filter() ! {
	mut app := Workshop{}
	local := all_focus_targets(workspace_log_source_tabs(&app, 420, false)!)
	assert local.len == 4
	assert local[0].selected
	assert (next_selection_target(local, local[0].id, .right) or { panic('missing log source') }).action == 'workspace_source_relay'
	app.workspace_log_source = 'stdout'
	request := all_focus_targets(workspace_log_source_tabs(&app, 420, true)!)
	assert request.map(it.action) == ['workspace_source_runtime', 'workspace_source_relay', 'workspace_source_stdout']
	assert request.last().selected
	app.environment_id = 'remote'
	app.workspace_log_source = ''
	remote := all_focus_targets(workspace_log_source_tabs(&app, 420, false)!)
	assert remote.map(it.action) == ['workspace_source_runtime', 'workspace_source_relay', 'workspace_source_application']
	app.workspace_log_application = 'app'
	application := all_focus_targets(workspace_log_source_tabs(&app, 420, false)!)
	assert application.len == 4
	assert application.last().selected
}

fn test_runtime_channels_are_one_tab_stop_and_disabled_during_lookup() {
	mut app := Workshop{runtime_catalog_channel: 'stable'}
	root := ui.screen(workbench_colors.paper, runtime_downloads_view(&app, 360))
	assert all_focus_targets(root).any(it.action == 'runtime_catalog_load')
	assert root.children.any(it.id == 'runtime_catalog_empty')
	channels := all_focus_targets(root).filter(it.id.starts_with('runtime_channel_filter:'))
	assert channels.map(it.action) == ['runtime_channel_all', 'runtime_channel_stable', 'runtime_channel_development']
	assert focus_targets(root).filter(it.id.starts_with('runtime_channel_filter:')).map(it.action) == ['runtime_channel_stable']
	app.runtime_catalog_busy = true
	busy := ui.screen(workbench_colors.paper, runtime_downloads_view(&app, 360))
	assert busy.children.all(it.id != 'runtime_catalog_empty')
	assert all_focus_targets(busy).all(!it.id.starts_with('runtime_channel_filter:'))
}

fn test_history_list_selection_does_not_compare_or_restore_until_action() ! {
	mut app := unsafe { workshop }
	saved := *app
	defer { unsafe { *app = saved } }
	unsafe {
		*app = Workshop{
			projects: [host.Project{name: 'fixture'}]
			snapshot: host.Snapshot{phase: .running, config_status: host.ConfigStatus{state: .effective}, recovery_history: [
				host.RecoveryVersionView{id: 'latest', number: 2, latest: true},
				host.RecoveryVersionView{id: 'previous', number: 1, saved: true},
			]}
		}
	}
	app.open_version_history()
	initial := ui.screen(workbench_colors.paper, version_history_view(app, 488))
	assert !menu_button_enabled(initial, 'history_restore_latest')
	handle_event('history_select_previous')
	assert app.history_after == 'previous' && app.sequence == 0 && !app.show_history_diff && !app.show_rollback
	root := ui.screen(workbench_colors.paper, version_history_view(app, 488))
	ui.validate_element_tree(root)!
	assert focus_targets(root).filter(it.id.starts_with('history_select_')).map(it.action) == ['history_select_previous']
	assert menu_button_enabled(root, 'history_restore_previous')
	handle_event('history_restore_previous')
	assert (<-app.worker.commands).action == .preview_rollback
}

fn test_field_comparison_keeps_redacted_changes_and_sources_in_both_panes() ! {
	fields := [host.ConfigFieldDiff{
		kind: 'Relay'
		component: 'edge'
		field: 'options.token'
		before: '[已脱敏]'
		after: '[已脱敏]'
		change: '修改'
		redacted: true
		source_before: 'include/old-relay.toml'
		source_after: 'include/new-relay.toml'
	}]
	for width in [488.0, 708.0] {
		panes, end := config_field_comparison('fixture_fields', fields, 'Before', 'After', 30, width)
		assert panes.len == 2
		ui.validate_element_tree(ui.screen(workbench_colors.paper, panes))!
		left := panes[0].children.last().children[0]
		right := panes[1].children.last().children[0]
		assert left.readonly && right.readonly
		assert left.text.contains('edge · token') && left.text.contains('[已脱敏]')
		assert right.text.contains('edge · token') && right.text.contains('[已脱敏]')
		assert left.text.contains('include/old-relay.toml') && right.text.contains('include/new-relay.toml')
		if width < 620 {
			assert panes[1].frame.y > panes[0].frame.y + panes[0].frame.height
		} else {
			assert panes[1].frame.x > panes[0].frame.x + panes[0].frame.width
		}
		assert end == panes.last().frame.y + panes.last().frame.height
	}
}

fn test_variable_list_omits_secret_values_and_preserves_selection() ! {
	mut app := Workshop{workspace_page: .variables, variable_editor: ApplicationVariableEditor{
		name: 'TOKEN'
		entries: [
			app_variables.Entry{name: 'VISIBLE', value: 'normal', configured: true},
			app_variables.Entry{name: 'TOKEN', value: 'private-fixture', secret: true, configured: true},
			app_variables.Entry{name: 'EMPTY', configured: true},
			app_variables.Entry{name: 'MISSING', secret: true},
		]
	}}
	root := ui.screen(workbench_colors.paper, application_variables_view(&app, 488))
	ui.validate_element_tree(root)!
	assert focus_targets(root).filter(it.id.starts_with('application_variable_pick_')).map(it.action) == ['application_variable_pick_TOKEN']
	selector := root.children.filter(it.id == 'application_variable_selector')[0]
	assert selector.box.bg == workbench_colors.sidebar
	assert selector.box.radius == 8
	assert !selector.children.any(it.id == 'application_variables_scroll_hint')
	list := selector.children.filter(it.id == application_variables_list_id)[0]
	token_rows := list.children[0].children.filter(it.children.any(it.id == 'application_variable_pick_TOKEN'))
	assert token_rows.len == 1
	token_row := token_rows[0]
	assert token_row.children[0].text == 'TOKEN'
	assert !token_row.children[1].text.contains('private-fixture')
	assert !token_row.children.last().accessibility_label.contains('private-fixture')
	assert focus_targets(root).any(it.id == 'application_variable_copy')
	assert app.handle_application_variable_event('application_variable_pick_TOKEN')
	assert app.variable_editor.value == '' && app.variable_editor.secret
	for width in [488.0, 720.0] {
		rows := application_variables_view(&app, width)
		ui.validate_element_tree(ui.screen(workbench_colors.paper, rows))!
		assert rows.any(it.id == 'application_variables_subtitle')
		field := rows.filter(it.id == 'application_variable_value')[0]
		assert field.text == ''
		assert field.placeholder == '密钥已设置（值已隐藏）'
	}
	assert app.variable_editor.value_placeholder(true) == ''
	app.variable_editor.value = 'replacement'
	assert app.variable_editor.value_placeholder(false) == ''
	assert app.handle_application_variable_event('application_variable_pick_EMPTY')
	assert app.variable_editor.value_placeholder(false) == '空值'
	assert app.variable_editor.value_placeholder(true) == ''
	assert app.handle_application_variable_event('application_variable_pick_MISSING')
	assert app.variable_editor.value_placeholder(false) == '变量值'
}

fn test_long_variable_list_has_a_taller_viewport_and_visible_scroll_hint() ! {
	app := Workshop{ variable_editor: ApplicationVariableEditor{
		entries: []app_variables.Entry{len: 13, init: app_variables.Entry{name: 'VAR_${index}'}}
	} }
	for width in [488.0, 720.0] {
		rows := application_variables_view(&app, width)
		ui.validate_element_tree(ui.screen(workbench_colors.paper, rows))!
		panel := rows.filter(it.id == 'application_variable_selector')[0]
		heading := panel.children.filter(it.id == 'application_variables_list_title')[0]
		hint := panel.children.filter(it.id == 'application_variables_scroll_hint')[0]
		list := panel.children.filter(it.id == application_variables_list_id)[0]
		assert heading.text.ends_with(' · 13')
		assert hint.frame.y + hint.frame.height <= list.frame.y
		assert list.frame.height >= 308
		assert list.frame.y + list.frame.height < panel.frame.height
		if width < 680 {
			form := rows.filter(it.id == 'application_variable_editor_title')[0]
			assert form.frame.y > panel.frame.y + panel.frame.height
		}
	}
}

fn test_disabling_secret_sends_an_explicit_type_change_without_clearing_the_value() ! {
	mut app := Workshop{
		workspace_page: .variables
		environment_id: 'remote'
		server_snapshot: host.ServerSnapshot{server_id: 'remote', connected: true}
		variable_editor: ApplicationVariableEditor{
			application: host.RuntimeApplication{
				identity: app_bundle.ApplicationIdentity{app_id: 'fixture'}
				engines: [host.ApplicationItem{id: 'app', kind: 'vjsx'}]
			}
			entries: [app_variables.Entry{name: 'TOKEN', secret: true, configured: true}]
		}
	}
	assert app.handle_application_variable_event('application_variable_pick_TOKEN')
	assert app.handle_application_variable_event('application_variable_secret')
	assert app.handle_application_variable_event('application_variable_save')
	command := <-app.server_worker.commands
	assert command.application_variables.change == app_variables.Change{
		action: 'set_with_secret'
		name: 'TOKEN'
		keep_value: true
	}
	app.receive_application_variables(host.ApplicationVariableResult{
		sequence: command.sequence
		view: app_variables.View{entries: [app_variables.Entry{name: 'TOKEN', configured: true, value: 'retained'}]}
	})
	assert !app.variable_editor.secret && app.variable_editor.value == 'retained'
}

fn test_sidebar_reveals_restored_and_appended_environments_without_resetting_manual_scroll() ! {
	projects := []host.Project{len: 12, init: host.Project{name: 'Environment ${index}', config_path: '/fixture/${index}/vhttpd.toml'}}
	mut app := Workshop{projects: projects, selected: 8}
	frame := ui.rect(0, 0, 218, 204)
	config, identity, index, colors := app.sidebar_environment_list(frame)
	assert config.state.selected == ['project_8']
	mut reveal := SidebarEnvironmentReveal{}
	offset := reveal.next_offset(config, identity, index) or { return error('restored selection was not revealed') }
	assert offset > 0
	assert reveal.next_offset(ui.ListConfig{...config, offset: offset}, identity, index) == none
	assert reveal.next_offset(config, identity, index) == none
	resized := ui.ListConfig{...config, offset: offset, frame: ui.rect(0, 0, 218, 160)}
	assert (reveal.next_offset(resized, identity, index) or { return error('resized viewport hid the selected row') }) > offset

	tree := workbench_list_rows(ui.list(config)!, config.id, colors, '')
	targets := all_focus_targets(tree)
	assert targets.len == projects.len
	assert focus_targets(tree).map(it.action) == ['project_8']
	assert (next_selection_target(targets, targets[8].id, .down) or { return error('missing next row') }).action == 'project_9'

	app.projects << host.Project{name: 'Appended', config_path: '/fixture/appended.toml'}
	app.selected = app.projects.len - 1
	next, next_identity, next_index, _ := app.sidebar_environment_list(frame)
	assert (reveal.next_offset(ui.ListConfig{...next, offset: offset}, next_identity, next_index) or { return error('new selection was not revealed') }) > offset
}

fn test_sidebar_remote_list_preserves_current_host_filter_and_actions() ! {
	app := Workshop{
		environment_id: 'server-a'
		remote_id: 'instance-b'
		remote_profiles: [
			host.RemoteProfile{id: 'instance-a', server_id: 'server-a', name: 'First'},
			host.RemoteProfile{id: 'instance-b', server_id: 'server-a', name: 'Second'},
			host.RemoteProfile{id: 'instance-c', server_id: 'server-b', name: 'Different server'},
		]
	}
	config, identity, index, colors := app.sidebar_environment_list(ui.rect(0, 0, 218, 204))
	assert index == 1 && identity == 'server-a/instance-b'
	assert config.items.map(it.title) == ['First', 'Second']
	tree := workbench_list_rows(ui.list(config)!, config.id, colors, '')
	assert focus_targets(tree).map(it.action) == ['remote_select_instance-b']
}

fn test_server_and_runtime_host_lists_keep_selection_and_existing_actions() ! {
	mut app := Workshop{
		remote_id: 'second'
		runtime_server_id: 'second'
		remote_servers: [
			host.RemoteServer{id: 'first', name: 'First'},
			host.RemoteServer{id: 'second', name: 'Second'},
		]
	}
	for width in [488.0, 708.0] {
		servers := ui.screen(workbench_colors.paper, remote_servers_view(&app, width))
		ui.validate_element_tree(servers)!
		assert focus_targets(servers).filter(it.action.starts_with('server_select_')).map(it.action) == ['server_select_second']
		runtimes := ui.screen(workbench_colors.paper, runtime_settings_view(&app, width))
		ui.validate_element_tree(runtimes)!
		assert all_focus_targets(runtimes).filter(it.action.starts_with('runtime_target_')).map(it.action) == ['runtime_target_', 'runtime_target_first', 'runtime_target_second']
		assert focus_targets(runtimes).filter(it.action.starts_with('runtime_target_')).map(it.action) == ['runtime_target_second']
	}
	app.server_busy = true
	busy := ui.screen(workbench_colors.paper, remote_servers_view(&app, 488))
	assert all_focus_targets(busy).all(!it.action.starts_with('server_select_'))
}

fn test_shared_status_components_keep_tone_and_accessible_text() ! {
	previous_mode := workbench_appearance_mode
	defer {
		workbench_appearance_mode = previous_mode
		apply_workbench_appearance()
	}
	for mode in [ui.ComponentThemeMode.light, .dark] {
		workbench_appearance_mode = mode
		apply_workbench_appearance()
		for tone in ['info', 'warning', 'danger', 'good'] {
			alert := state_notice('fixture_notice', 'Status', 'Check the host name.',
				ui.rect(0, 0, 360, 80), tone)
			assert alert.accessibility_role == 'alert'
			assert alert.accessibility_label.contains('Check the host name.')
			assert alert.children[1].text_style.color == workbench_colors.muted
			background, color := state_colors(tone)
			assert alert.box.bg != background
			assert alert.box.border_color != color
			assert alert.children[0].text_style.color == if tone == 'info' { workbench_colors.ink } else { color }
		}
		badge := relay_status_badge('fixture_badge', 'Connected', 'good', 0, 0, 108)
		assert badge.accessibility_role == 'status' && badge.accessibility_label == 'Connected'
		assert badge.box.bg == workbench_colors.good_background
	}
}

fn test_sidebar_running_status_emphasizes_light_theme_only() ! {
	previous_mode := workbench_appearance_mode
	defer {
		workbench_appearance_mode = previous_mode
		apply_workbench_appearance()
	}
	path := '/fixture/running/vhttpd.toml'
	app := Workshop{
		projects: [host.Project{name: 'Running', config_path: path},
			host.Project{name: 'Stopped', config_path: '/fixture/stopped/vhttpd.toml'}]
		local_processes: {path: host.Phase.running}
	}
	for mode in [ui.ComponentThemeMode.light, .dark] {
		set_workbench_appearance_mode(mode)
		config, _, _, colors := app.sidebar_environment_list(ui.rect(0, 0, 218, 204))
		tree := workbench_list_rows(ui.list(config)!, config.id, colors, '')
		running := failure_test_element([tree], ui.list_row_action(config.id, 'project_0') + '_container')!
		stopped := failure_test_element([tree], ui.list_row_action(config.id, 'project_1') + '_container')!
		assert running.children[1].text_style.bold == (mode == .light)
		assert running.children[1].text_style.color == if mode == .light { u32(0x006b31) } else { workbench_component_theme.success }
		assert !stopped.children[1].text_style.bold
		assert stopped.children[1].text_style.color == workbench_colors.muted
	}
}

fn test_relay_detail_tabs_follow_connection_scope_and_testing_state() {
	mut app := Workshop{shared_id: 'fixture', shared_protocol: 'vhttpd', shared_detail_tab: 'history'}
	for width in [320.0, 520.0] {
		tabs := all_focus_targets(ui.screen(workbench_colors.paper, shared_relay_detail(&app, width))).filter(it.id.starts_with('shared_detail_tabs:'))
		assert tabs.map(it.action) == ['shared_detail_connection', 'shared_detail_history', 'shared_detail_binding']
		assert tabs[1].selected
		assert tabs.last().frame.x + tabs.last().frame.width <= width
		assert (next_selection_target(tabs, tabs[1].id, .left) or { panic('missing Relay tab') }).action == 'shared_detail_connection'
	}
	app.shared_protocol = 'websocket'
	app.shared_detail_tab = 'binding'
	tabs := all_focus_targets(ui.screen(workbench_colors.paper, shared_relay_detail(&app, 320))).filter(it.id.starts_with('shared_detail_tabs:'))
	assert tabs.map(it.action) == ['shared_detail_connection', 'shared_detail_history']
	assert tabs[0].selected
	app.shared_testing = true
	assert all_focus_targets(ui.screen(workbench_colors.paper, shared_relay_detail(&app, 320))).all(!it.id.starts_with('shared_detail_tabs:'))
}

fn test_saved_relay_actions_follow_form_fields_in_layout_and_tab_order() ! {
	relay := host.SharedRelay{id: 'fixture', protocol: 'vhttpd', name: 'Fixture',
		url: 'wss://example.com/relay', relay_id: 'edge'}
	mut app := Workshop{shared_relays: [relay], shared_id: relay.id, shared_protocol: relay.protocol,
		shared_name: relay.name, shared_url: relay.url, shared_remote_id: relay.relay_id, shared_detail_tab: 'connection'}
	for width in [280.0, 520.0] {
		rows := shared_relay_detail(&app, width)
		root := ui.screen(workbench_colors.paper, rows)
		ui.validate_element_tree(root)!
		hint := failure_test_element(rows, 'shared_auth_hint')!
		for action in ['shared_save', 'shared_test', 'shared_delete'] {
			control := failure_test_element(rows, action + '_container')!
			assert control.frame.y > hint.frame.y + hint.frame.height
			assert control.frame.x + control.frame.width <= width
		}
		focus := all_focus_targets(root).map(it.id)
		assert focus[focus.len - 4..] == ['shared_token', 'shared_save', 'shared_test', 'shared_delete']
	}
	for tab in ['history', 'binding'] {
		app.shared_detail_tab = tab
		assert !shared_relay_detail(&app, 520).any(it.id in ['shared_save_container', 'shared_test_container', 'shared_delete_container'])
	}
}

fn test_local_remote_overview_share_config_severity_and_never_confirm_disconnected_state() {
	for status in [host.ConfigStatus{state: .effective}, host.ConfigStatus{state: .pending, pending: true}, host.ConfigStatus{state: .unavailable}, host.ConfigStatus{}] {
		local := Workshop{projects: [host.Project{config_path: '/fixture/config.toml'}], snapshot: host.Snapshot{phase: .running}, config_statuses: {'/fixture/config.toml': status}}
		remote := Workshop{environment_id: 'fixture', remote_snapshot: host.RemoteSnapshot{connected: true, instance: host.RemoteInstance{ready: true}, config_status: status}}
		a := workspace_runtime_status(&local)
		b := workspace_runtime_status(&remote)
		assert a.title == b.title && a.tone == b.tone
		if status.pending { assert a.title.contains('待重启') && a.tone == 'warning' }
	}
	lost := Workshop{environment_id: 'fixture', remote_snapshot: host.RemoteSnapshot{instance: host.RemoteInstance{ready: true}, config_status: host.ConfigStatus{state: .effective}}}
	assert workspace_runtime_status(&lost).tone == 'warning'
	assert !workspace_runtime_status(&lost).title.contains('已生效')
	failed := Workshop{snapshot: host.Snapshot{phase: .failed}}
	assert workspace_runtime_status(&failed).tone == 'danger'
	restarting := Workshop{environment_id: 'fixture', remote_snapshot: host.RemoteSnapshot{restarting: true, config_status: host.ConfigStatus{state: .effective}}}
	assert workspace_runtime_status(&restarting).title == '正在重启并检查生效'
	assert workspace_runtime_status(&restarting).tone != 'good'
}

fn test_buttons_measure_single_line_titles_wrap_rows_and_keep_trailing_header_action() ! {
	$if macos {
		for _, path in load_workbench_fonts(os.join_path(@VMODROOT, 'desktop/bin/vhttpd-workbench.app/Contents/Resources/fonts'))! { register_workbench_font(path)! }
	}
	for width in [320.0, 488.0, 708.0] {
		root := ui.view('form', ui.rect(0, 0, width, 180), ui.BoxStyle{}, [
			label('heading', '服务器', 0, 0, width - 120, 24, workbench_colors.ink),
			button('back', '返回运行环境', width - 100, 0, 100, false, true),
			button('restart', '重启并检查整个项目生效', 0, 60, 150, true, true),
			button('check', 'Check configuration', 162, 60, 140, false, false),
			label('detail', 'Following content', 0, 108, width, 12, workbench_colors.muted),
		])
		layout := workbench_text_layout(workbench_font_layout(root))
		back := layout.children[1]
		assert back.frame.x + back.frame.width <= width
		assert back.children[0].text == '返回运行环境'
		assert back.children[0].text_style.lines == 1
		first := layout.children[2]
		second := layout.children[3]
		assert first.frame.x + first.frame.width <= width
		assert second.frame.x + second.frame.width <= width
		assert second.frame.y >= first.frame.y + first.frame.height || second.frame.x >= first.frame.x + first.frame.width
		assert layout.children[4].frame.y >= second.frame.y + second.frame.height
		assert second.children.last().enabled == false
		assert first.children.last().frame.width == first.frame.width
		ui.validate_element_tree(layout)!
	}
}

fn test_arrowing_runtime_list_never_stops_the_running_process() {
	mut app := unsafe { workshop }
	saved := *app
	defer { unsafe { *app = saved } }
	unsafe {
		*app = Workshop{
			projects: [host.Project{name: 'A', config_path: '/fixture/a.toml'}, host.Project{name: 'B', config_path: '/fixture/b.toml'}]
			selected: 0
			snapshot: host.Snapshot{phase: .running, pid: 123, project: '/fixture/a.toml'}
			keyboard_navigation_focus: ui.list_row_action(sidebar_environments_id, 'project_0')
		}
	}
	workbench_physical_key(ui.KeyEvent{code: .down})
	assert app.keyboard_navigation_focus == ui.list_row_action(sidebar_environments_id, 'project_1')
	assert app.selected == 0 && app.snapshot.pid == 123 && app.snapshot.phase == .running
	assert app.sequence == 0
	select {
		_ := <-app.worker.commands { assert false, 'arrow navigation dispatched a lifecycle command' }
		else {}
	}
}

fn test_selecting_another_local_environment_only_selects_its_manager() {
	first := host.Project{name: 'A', config_path: '/fixture/a.toml'}
	second := host.Project{name: 'B', config_path: '/fixture/b.toml'}
	mut app := Workshop{
		projects: [first, second]
		snapshot: host.Snapshot{phase: .running, pid: 123, project: first.config_path}
		local_processes: {first.config_path: host.Phase.running}
	}
	app.choose_project(1)
	assert app.selected == 1
	command := <-app.worker.commands
	assert command.action == .select_project && command.project == second
	select {
		_ := <-app.worker.commands { assert false, 'switch dispatched an extra command' }
		else {}
	}
	config, _, _, _ := app.sidebar_environment_list(ui.rect(0, 0, 220, 300))
	assert config.items[0].description.contains(ui_text('运行中'))
	assert !app.can_change_default_runtime()
}

fn test_standalone_trailing_button_grows_left_and_preserves_full_title() ! {
	$if macos {
		for _, path in load_workbench_fonts(os.join_path(@VMODROOT, 'desktop/bin/vhttpd-workbench.app/Contents/Resources/fonts'))! { register_workbench_font(path)! }
	}
	for width in [320.0, 488.0, 583.0, 708.0] {
		root := ui.view('remote_page', ui.rect(0, 0, width, 150), ui.BoxStyle{}, [
			label('heading', '远端运行环境', 0, 0, width - 120, 24, workbench_colors.ink),
			button('back', '运行环境概览', width - 100, 8, 100, false, true),
			label('hint', 'Following content', 0, 62, width, 12, workbench_colors.muted),
		])
		layout := workbench_text_layout(workbench_font_layout(root))
		back := layout.children[1]
		assert back.children[0].text == '运行环境概览'
		assert back.children[0].text_style.lines == 1
		assert back.frame.x + back.frame.width == width
		assert back.children.last().frame.width == back.frame.width
		assert back.frame.x >= 0
	}
	root := ui.view('actions', ui.rect(0, 0, 488, 100), ui.BoxStyle{}, [
		button('save', '保存', 0, 0, 75, false, true),
		button('connect', '保存并连接', 324, 0, 164, true, true),
	])
	layout := workbench_text_layout(workbench_font_layout(root))
	assert layout.children[1].frame.x == 324
	assert layout.children[1].frame.y == 0
}

fn test_cjk_wrapping_does_not_orphan_closing_punctuation() ! {
	$if macos {
		for _, path in load_workbench_fonts(os.join_path(@VMODROOT, 'desktop/bin/vhttpd-workbench.app/Contents/Resources/fonts'))! { register_workbench_font(path)! }
	}
	style := ui.TextStyle{size: 14, font_family: workbench_ui_font}
	for punctuation in ['。', '，', '）', '】'] {
		source := '实例实例实例实例' + punctuation
		width := math.max(workbench_label_width('实例', style),
			workbench_label_width('例' + punctuation, style))
		wrapped := workbench_wrap_label(source, style, width)
		assert wrapped.text.replace('\n', '') == source
		assert wrapped.lines > 1
		assert !wrapped.text.split('\n').any(it == punctuation)
		for line in wrapped.text.split('\n') { assert workbench_label_width(line, style) <= width }
	}
}

fn test_switching_hosts_restores_their_own_ssh_and_runtime_views() {
	first := host.RemoteServer{id: 'first', name: 'first'}
	second := host.RemoteServer{id: 'second', name: 'second'}
	first_profile := host.RemoteProfile{id: 'first-runtime', server_id: first.id}
	second_profile := host.RemoteProfile{id: 'second-runtime', server_id: second.id}
	mut app := Workshop{
		remote_servers: [first, second]
		remote_profiles: [first_profile, second_profile]
	}
	app.select_remote_profile(first_profile)
	first_ssh := host.ServerSnapshot{server: first, server_id: first.id, connected: true, control_path: '/fixture/first', sequence: 1}
	second_ssh := host.ServerSnapshot{server: second, server_id: second.id, connected: true, control_path: '/fixture/second', sequence: 2}
	app.server_snapshot = app.receive_server_sessions(host.ServerSnapshot{sessions: {
		first.id: first_ssh
		second.id: second_ssh
	}}) or { panic('Selected host is missing') }
	app.receive_remote_sessions(host.RemoteSnapshot{sessions: {
		first_profile.id: host.RemoteSnapshot{profile_id: first_profile.id, connected: true, sequence: 3}
		second_profile.id: host.RemoteSnapshot{profile_id: second_profile.id, connected: true, sequence: 4}
	}})
	assert app.server_snapshot.server_id == first.id && app.server_snapshot.connected
	assert app.remote_snapshot.profile_id == first_profile.id && app.remote_snapshot.connected

	app.select_remote_profile(second_profile)
	assert app.server_snapshot.server_id == second.id && app.server_snapshot.connected
	assert app.remote_snapshot.profile_id == second_profile.id && app.remote_snapshot.connected

	app.select_remote_profile(first_profile)
	select {
		_ := <-app.server_worker.commands { assert false, 'Page selection queued a host action' }
		else {}
	}
	select {
		_ := <-app.remote_worker.commands { assert false, 'Page selection queued a runtime action' }
		else {}
	}
	app.server_snapshot = app.receive_server_sessions(host.ServerSnapshot{sessions: {
		first.id: first_ssh
		second.id: host.ServerSnapshot{server_id: second.id, sequence: 5}
	}}) or { panic('Background disconnect replaced the selected host') }
	app.receive_remote_sessions(host.RemoteSnapshot{profile_id: second_profile.id, sequence: 6})
	assert app.server_snapshot.server_id == first.id && app.server_snapshot.connected
	assert app.remote_snapshot.profile_id == first_profile.id && app.remote_snapshot.connected
	assert !app.server_sessions[second.id].connected
	assert !app.remote_sessions[second_profile.id].connected
	mut cleanup_seen := false
	select {
		action := <-app.remote_worker.commands {
			assert action.action == .disconnect_host
			assert action.profile.server_id == second.id
			assert action.control_path == second_ssh.control_path
			cleanup_seen = true
		}
		else {}
	}
	assert cleanup_seen
}

fn test_brand_links_in_sidebar_and_about() ! {
	mut app := unsafe { workshop }
	saved := *app
	defer { unsafe { *app = saved } }
	unsafe { *app = Workshop{} }
	for prefix in ['sidebar', 'about'] {
		app.about_open = prefix == 'about'
		tree := build_window()
		ui.validate_element_tree(tree)!
		for key, url in {'website': 'https://vhttpd.dev/', 'copyright': 'https://bullsoft.org/'} {
			id := prefix + '_' + key
			link := failure_test_element(tree.children, id)!
			assert link.enabled
			expected := match id {
				'sidebar_website' { ui_text('官网 ↗') }
				'about_website' { 'vhttpd.dev ↗' }
				else { '© Bullsoft.org' }
			}
			assert link.accessibility_label == expected
			assert (brand_url(id) or { "" }) == url
		}
	}
}

fn test_sidebar_website_stays_on_product_line() ! {
	previous := workbench_language
	defer { workbench_language = previous }
	for lang, title in {'zh-CN': '官网 ↗', 'en': 'Website ↗'} {
		workbench_language = lang
		for width in [sidebar_min_width, 260.0, sidebar_max_width] {
			brand := workbench_text_layout(localize_element(workbench_font_layout(sidebar_brand('', width))))
			name := failure_test_element(brand.children, 'brand')!
			version := failure_test_element(brand.children, 'local_label')!
			link := failure_test_element(brand.children, 'sidebar_website_container')!
			caption := failure_test_element(link.children, 'sidebar_website_caption')!
			assert name.text == 'vhttpd'
			assert !version.text.contains('\n')
			assert caption.text == title
			for item in [name, caption, version] {
				assert workbench_label_width(item.text, item.text_style) + 2 <= item.frame.width
			}
			assert link.frame.x >= name.frame.x + name.frame.width
			assert link.frame.x + link.frame.width == brand.frame.width
			assert link.frame.y + link.frame.height <= version.frame.y
			assert link.frame.y + link.frame.height > name.frame.y
			assert link.frame.y < name.frame.y + name.frame.height
		}
	}
}
