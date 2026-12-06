module main

import app_meta
import host
import os
import ui2

fn (mut app Workshop) open_local_application_deployment(id string) {
	if app.environment_id != '' || app.selected < 0 || app.selected >= app.projects.len
		|| app.server_busy || app.server_snapshot.busy || app.deployment_running() {
		return
	}
	for application in app.workspace_data().applications {
		if application.id != id { continue }
		source := host.local_application_deploy_source(app.projects[app.selected].config_path, application) or {
			ui_alert('无法继续部署', host.application_identity_hint(err.msg()))
			return
		}
		meta := app_meta.read(source.workdir) or {
			ui_alert('无法继续部署', host.application_identity_hint(err.msg()))
			return
		}
		app.handle_component_event('component_open')
		app.component_deploy = true
		app.component_file = source.config_path
		app.component_deploy_source = source
		app.component_deploy_app_id = meta.id
		app.show_development = false
		app.workspace_application = application.id
		app.workspace_page = .applications
		app.component_name = if application.identity.component != '' {
			application.identity.component
		} else {
			meta.name
		}
		app.component_target = ''
		app.component_deploy_server = ''
		return
	}
}

fn (app &Workshop) component_remote() bool {
	return app.component_deploy || app.environment_id != ''
}

fn (app &Workshop) component_deploy_connected() bool {
	return app.component_deploy_server != '' && app.server_snapshot.connected
		&& app.server_snapshot.server_id == app.component_deploy_server
		&& app.server_form() == app.server_snapshot.server
}

fn (app &Workshop) component_deploy_targets() []host.RemoteProfile {
	if !app.component_deploy_connected() { return []host.RemoteProfile{} }
	return app.server_snapshot.projects.filter(it.server_id == app.component_deploy_server
		&& it.runtime_id != ''
		&& it.config_path == os.join_path(app.server_snapshot.root, 'instances', it.name, 'vhttpd.toml'))
}

fn (mut app Workshop) handle_component_deployment_target(event string) bool {
	if !app.component_deploy || !app.show_component_install { return false }
	if event.starts_with('component_deploy_server_') {
		id := event.all_after('component_deploy_server_')
		for server in app.remote_servers {
			if server.id != id { continue }
			app.component_deploy_server = id
			app.component_target = ''
			app.load_server_form(server)
			app.component_deploy_connection_open = !app.component_deploy_connected()
			app.reset_component_preview()
			break
		}
		return true
	}
	if event.starts_with('component_deploy_target_') {
		id := event.all_after('component_deploy_target_')
		if app.component_deploy_targets().any(it.id == id) {
			app.component_target = id
			app.reset_component_preview()
		}
		return true
	}
	match event {
		'component_deploy_add_server' {
			id := host.new_remote_id() or { return true }
			app.component_deploy_server = id
			app.component_target = ''
			app.load_server_form(host.RemoteServer{ id: id })
			app.component_deploy_connection_open = true
			app.reset_component_preview()
		}
		'component_deploy_connect' {
			app.component_deploy_connection_open = app.component_deploy_server != '' && !app.component_deploy_connected()
		}
		'component_deploy_start' {
			if app.component_deploy_targets().any(it.id == app.component_target) {
				sequence := app.server_sequence
				app.server_upgrade_project = app.component_target
				app.server_command(.start, '')
				if app.server_sequence != sequence {
					app.server_busy = true
					app.reset_component_preview()
				}
			}
		}
		'component_deploy_manage' {
			if app.component_deploy_connected() {
				app.show_component_install = false
				app.component_deploy = false
				app.handle_server_event('server_runtime')
			}
		}
		else { return false }
	}
	return true
}

fn component_deployment_target_view(app &Workshop, width f64, y_start f64, busy bool) ([]ui2.Element, f64) {
	mut y := y_start
	mut rows := [label('component_deploy_machine_label', '选择目标服务器', 0, y, width, 14, workbench_colors.ink)]
	y += 34
	if app.remote_servers.len > 0 {
		items := app.remote_servers.map(ui2.ListItem{
			id: 'component_deploy_server_' + it.id
			title: it.name
			description: it.ssh_host
			enabled: !busy
		})
		height := workbench_item_list_height(items, 220)
		if list := workbench_item_list('workbench_list_component_servers', ui_text('选择目标服务器'),
			ui2.rect(0, y, width, height), items, 'component_deploy_server_' + app.component_deploy_server) {
			rows << list
			y += height + 8
		}
	}
	rows << button('component_deploy_add_server', '添加服务器…', 0, y, 140, false, !busy)
	y += 52
	if app.component_deploy_server == '' {
		return rows, y
	}
	if !app.component_deploy_connected() {
		rows << button('component_deploy_connect', '连接服务器…', 0, y, 140, true, !busy)
		return rows, y + 52
	}
	rows << label('component_deploy_environment_label', '选择目标运行环境', 0, y, width, 14, workbench_colors.ink)
	y += 34
	targets := app.component_deploy_targets()
	if targets.len > 0 {
		items := targets.map(ui2.ListItem{id: 'component_deploy_target_' + it.id, title: it.name, enabled: !busy})
		height := workbench_item_list_height(items, 220)
		if list := workbench_item_list('workbench_list_component_targets', ui_text('选择目标运行环境'),
			ui2.rect(0, y, width, height), items, 'component_deploy_target_' + app.component_target) {
			rows << list
			y += height + 8
		}
	}
	if targets.any(it.id == app.component_target) {
		rows << button('component_deploy_start', '启动目标环境', 0, y, 150, false, !busy)
		y += 48
		if app.component_sequence == 0 && app.server_snapshot.error {
			rows << state_notice('component_deploy_start_error', '运行环境操作未完成',
				app.server_snapshot.message, ui2.rect(0, y, width, 92), 'warning')
			y += 104
		}
	}
	if targets.len == 0 {
		rows << state_notice('component_deploy_no_environment', '这台服务器还没有可部署的运行环境',
			'请先在目标服务器上安装运行包并创建运行环境。', ui2.rect(0, y, width, 92), 'info')
		y += 104
		rows << button('component_deploy_manage', '管理运行环境 →', 0, y, 175, true, !busy)
		y += 52
	}
	return rows, y
}

const deployment_connection_modal_id = 'component_deploy_connection_modal'

fn (app &Workshop) component_deploy_connection_active() bool {
	return app.show_component_install && app.component_deploy && app.component_deploy_connection_open
}

fn (mut app Workshop) close_component_deploy_connection() {
	if (app.server_busy || app.server_snapshot.busy || app.server_snapshot.host_key.id != '')
		&& !app.component_deploy_connected() {
		app.server_command(.disconnect, '')
	}
	app.component_deploy_connection_open = false
	app.remote_password = ''
}

fn (mut app Workshop) sync_component_deploy_connection() {
	if app.component_deploy_connection_active() && !app.server_snapshot.busy && !app.server_snapshot.error
		&& app.server_snapshot.root != ''
		&& app.component_deploy_connected() {
		app.component_deploy_connection_open = false
		app.remote_password = ''
	}
}

fn component_deploy_connection_view(app &Workshop, bounds ui2.Rect) !ui2.Element {
	form := server_detail_view(app, connection_dialog_width(bounds) - 48, true)
	return connection_dialog(deployment_connection_modal_id, 'component_deploy_connection_close', '连接服务器', bounds, form)
}
