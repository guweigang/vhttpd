module main

import devmcp
import host
import json2 as json
import os
import ui

struct DevelopmentConnectionResult {
	service     &devmcp.Service = unsafe { nil }
	error       string
}

fn development_connect(worker host.Worker, existing &devmcp.Service, projects []host.Project, directory string, binary string, results chan DevelopmentConnectionResult) {
	mut service := existing
	if isnil(service) {
		service = devmcp.start_global(worker, projects, binary, desktop_version) or {
			results <- DevelopmentConnectionResult{ error: err.msg() }
			return
		}
	}
	if directory != '' {
		service.add_source_workspace(worker, directory, desktop_version) or {
			if isnil(existing) { service.close() }
			results <- DevelopmentConnectionResult{ error: err.msg() }
			return
		}
	}
	results <- DevelopmentConnectionResult{ service: service }
}

fn (mut app Workshop) poll_development() {
	select {
		result := <-app.development_ingress_reply {
			app.development_ingress = result
			app.development_ingress_pending = false
			ui.refresh()
		}
		else {}
	}
	if !app.development_pending && !isnil(app.development_service) {
		app.development_service.use_default_relay(app.default_relay)
	}
	if !app.development_pending && !isnil(app.development_service) && app.development_service.poll_relay() {
		app.development_message = 'Relay 授权已过期或 Agent 已退出，发布已关闭。'
		ui.refresh()
	}
	if !app.development_pending && !isnil(app.development_service) {
		if binary := app.development_service.requested_runtime(app.binary) {
			if !app.runtime_busy { app.inspect_binary(binary, false) }
		}
		app.development_service.update_targets(app.projects, app.binary, app.runtime_info.version)
		targets := app.development_relay_choices.filter(it.id == app.development_relay_id)
		target := if targets.len == 1 { targets[0] } else { host.SharedRelay{} }
		if app.development_service.poll_relay_calls(app.worker, desktop_version, target, app.development_relay_url.trim_space(), fn (message string) bool {
			return ui_confirm_action('确认 Workbench MCP 操作', message, '允许', false)
		}, devmcp.ManagementTargets{ local: app.snapshot, worker: app.server_worker, servers: app.remote_servers, profiles: app.remote_profiles, server: app.server_snapshot, runtime: app.remote_snapshot, server_sessions: app.server_sessions, runtime_sessions: app.remote_sessions }, app.development_remote_hub) {
			ui.refresh()
		}
	}
	select {
		result := <-app.development_results {
			app.development_pending = false
			if result.error != '' {
				app.development_message = result.error
				return
			}
			app.development_service = result.service
			app.development_message = '全局 MCP 已开启。调用 context_get 或 targets_list 查找目标。'
		}
		else {
		}
	}
}

fn (mut app Workshop) inspect_development_ingress() {
	if app.development_ingress_pending { return }
	profile := app.default_relay_environment() or { return }
	connection := app.default_relay_connection() or { return }
	session := app.server_sessions[profile.server_id] or { app.server_snapshot }
	if !session.connected || session.server_id != profile.server_id {
		app.development_ingress = host.McpPublicIngress{error: '请先连接绑定的远端主机，再读取网关回源地址。'}
		return
	}
	select {
		app.server_worker.commands <- host.ServerCommand{action: .mcp_public_ingress, server: session.server, project_id: profile.id, shared_relay: connection, mcp_public_ingress_reply: app.development_ingress_reply} {
			app.development_ingress = host.McpPublicIngress{}
			app.development_ingress_pending = true
		}
		else { app.development_ingress = host.McpPublicIngress{error: '服务器正在处理其他操作，请稍后重试。'} }
	}
}

fn (mut app Workshop) refresh_development_apps() {
	app.development_apps = []host.DevelopmentApplication{}
	app.development_message = ''
	app.development_catalog_project = host.Project{}
	app.development_application = ''
	if app.environment_id != '' { return }
	if app.selected < 0 || app.selected >= app.projects.len { return }
	project := app.projects[app.selected]
	// Keep the displayed application inventory paired with the project it came from.
	app.development_catalog_project = project
	if !os.is_file(project.config_path) {
		app.development_message = '当前运行环境的配置文件不存在，请重新导入或选择其他运行环境。'
		return
	}
	app.development_apps = host.development_applications(project) or {
		app.development_message = err.msg()
		return
	}
	app.development_project = project
	app.development_application = if app.development_apps.any(it.id == app.workspace_application) {
		app.workspace_application
	} else if app.development_apps.len > 0 {
		app.development_apps[0].id
	} else {
		''
	}
}

fn (mut app Workshop) sync_development_apps() {
	if app.environment_id != '' {
		if app.development_catalog_project.config_path != '' { app.refresh_development_apps() }
		return
	}
	if app.selected < 0 || app.selected >= app.projects.len { return }
	if app.development_catalog_project != app.projects[app.selected] {
		app.refresh_development_apps()
	}
}

fn (mut app Workshop) start_development(directory string) {
	if app.development_pending || (directory == '' && !isnil(app.development_service)) { return }
	if isnil(app.development_service) && !ui_confirm_action('开启全局 MCP', '允许持有本机凭据的受信任客户端访问 Desktop 已登记的目标，编辑应用并操作运行环境？', '开启', true) { return }
	app.development_pending = true
	app.development_message = '正在准备全局 MCP…'
	spawn development_connect(app.worker, app.development_service, app.projects.clone(), directory, app.binary, app.development_results)
}

fn (app &Workshop) workspace_mcp_target() ?map[string]string {
	if app.environment_id == '' {
		if app.selected < 0 || app.selected >= app.projects.len { return none }
		project := app.projects[app.selected]
		if project.config_path == '' || project.source_workspace { return none }
		return {
			'name': project.name
			'environment_id': devmcp.environment_id(project)
		}
	}
	for profile in app.remote_profiles {
		if profile.id != '' && profile.id == app.remote_id && profile_environment(profile) == app.environment_id {
			mut target := {
				'name': profile.name
				'target_id': profile.id
			}
			if profile.server_id != '' { target['host_id'] = profile.server_id }
			return target
		}
	}
	return none
}

fn (app &Workshop) workspace_mcp_button(width f64, y f64) ui.Element {
	return button('workspace_mcp', 'MCP', width - 78, y, 78, false, !app.development_pending)
}

fn (mut app Workshop) handle_development_event(event string) bool {
	match event {
		'mcp_bind_default_relay' { app.bind_default_relay() }
		'mcp_inspect_ingress' { app.inspect_development_ingress() }
		'workspace_mcp' {
			if app.development_pending { return true }
			target := app.workspace_mcp_target() or { return true }
			if isnil(app.development_service) {
				return app.handle_development_event('mcp_settings')
			}
			app.workspace_mcp_message = if ui.set_clipboard_text(json.encode(target, prettify: true)) {
				'已复制 MCP 目标信息。'
			} else {
				'无法复制 MCP 目标信息。'
			}
		}
		'mcp_settings', 'mcp_refresh' {
			app.show_development = true
			app.refresh_development_apps()
			if event == 'mcp_settings' && app.environment_id == '' {
				if profile := app.default_relay_environment() {
					session := app.server_sessions[profile.server_id] or { app.server_snapshot }
					if session.connected && session.server_id == profile.server_id {
						app.inspect_development_ingress()
					}
				}
			}
		}
		'mcp_application' {
			value := ui.text(event)
			for item in app.development_apps {
				if development_app_title(item) == value {
					app.development_application = item.id
					break
				}
			}
		}
		'mcp_source_open' {
			if !app.development_pending {
				dirs := ui.open_folder_dialog(
					title:     ui_text('选择源码工作区（无需安装）')
					directory: if app.development_project.workdir != '' {
						app.development_project.workdir + os.path_separator
					} else {
						os.home_dir()
					}
				)
				if dirs.len > 0 && ui_confirm_action('授权源码工作区 MCP', '允许受信任的客户端在此目录内绑定项目、编辑源码和运行 vhttpd？不会安装或复制现有项目。\n' + os.real_path(dirs[0]), '授权', true) {
					app.start_development(dirs[0])
				}
			}
		}
		'mcp_start' { app.start_development('') }
		'mcp_remote_hub_target' {
			projects := app.server_snapshot.projects.filter(it.id == app.remote_id)
			if !app.server_snapshot.connected || app.server_snapshot.server_id != app.environment_id
				|| projects.len != 1 {
				return true
			}
			app.development_remote_hub = host.McpHubTarget{ worker: app.server_worker, server: app.server_snapshot.server, project_id: app.remote_id, runtime_id: projects[0].runtime_id }
			app.development_message = '已选择专用 Hub 目标。返回本机 MCP 页填写 HTTPS 地址，再调用 relay_status 和 relay_create_prepare。'
		}
		'mcp_relay_refresh' {
			app.development_remote_hub = host.McpHubTarget{}
			app.development_relay_choices = host.load_shared_relays() or {
				app.development_message = err.msg()
				return true
			}
			app.development_relay_choices = app.development_relay_choices.filter(it.is_native() && it.url.starts_with('wss://'))
			if !app.development_relay_choices.any(it.id == app.development_relay_id) {
				app.development_relay_id = if app.development_relay_choices.len == 1 {
					app.development_relay_choices[0].id
				} else {
					''
				}
			}
		}
		'mcp_relay_target' {
			value := ui.text(event)
			for relay in app.development_relay_choices {
				if development_relay_title(relay) == value {
					app.development_remote_hub = host.McpHubTarget{}
					app.development_relay_id = relay.id
					break
				}
			}
		}
		'mcp_relay_url' { app.development_relay_url = ui.text(event) }
		'mcp_relay_read', 'mcp_relay_edit' {
			if app.development_pending || isnil(app.development_service) { return true }
			targets := if !isnil(app.default_relay) { [app.default_relay.connection] } else { app.development_relay_choices.filter(it.id == app.development_relay_id) }
			if app.default_relay_binding.target_id != '' && app.default_relay_state != 'registered' {
				app.development_message = '本机 Relay 尚未连接。'
				return true
			}
			if targets.len != 1 {
				app.development_message = '请先从本机 Relay 连接库选择目标。'
				return true
			}
			if app.selected < 0 || app.selected >= app.projects.len || app.development_catalog_project != app.projects[app.selected] {
				app.refresh_development_apps()
				app.development_message = '运行环境已变化，请重新选择发布应用。'
				return true
			}
			selected := app.development_apps.filter(it.id == app.development_application)
			if selected.len != 1 || app.environment_id != '' {
				app.development_message = '请选择要发布的本机应用。'
				return true
			}
			app.development_service.select_application(app.worker, app.development_catalog_project, selected[0].id, app.binary, selected[0].root) or {
				app.development_message = err.msg()
				return true
			}
			writable := event == 'mcp_relay_edit'
			if writable && !ui_confirm_action('授权 Relay 编辑', '授权远端客户端修改当前应用源码并启停整个本地运行环境。授权在一小时后到期。', '授权', true) {
				return true
			}
			public_url := if app.development_relay_url.trim_space() == '' { app.default_public_mcp_url() } else { app.development_relay_url.trim_space() }
			app.development_service.publish_relay(app.worker, desktop_version, targets[0], public_url, writable) or {
				app.development_message = err.msg()
				return true
			}
			app.development_message = 'Relay Agent 已启动，可用下方的 HTTPS 地址和 Bearer 配置客户端。'
		}
		'mcp_relay_revoke' {
			if !app.development_pending && !isnil(app.development_service) {
				app.development_service.revoke_relay()
				app.development_message = if app.development_service.relay_cleanup_pending() {
					'本机授权已撤销。远端 Hub 待回收，请重新连接原服务器后重试。'
				} else {
					'Relay 授权已撤销。'
				}
			}
		}
		'mcp_stop' {
			if app.development_pending { return true }
			if !isnil(app.development_service) {
				app.development_service.close()
				app.development_service = unsafe { nil }
			}
			app.development_message = 'MCP 已关闭。'
			app.refresh_development_apps()
		}
		'mcp_new_application' {
			app.show_development = false
			app.handle_component_event('application_new_open')
		}
		'mcp_back' { app.show_development = false }
		else { return false }
	}
	return true
}

fn development_mcp_view(app &Workshop, width f64) []ui.Element {
	running := !isnil(app.development_service)
	busy := app.development_pending
	selected := app.development_apps.filter(it.id == app.development_application)
	title := if selected.len == 1 { development_app_title(selected[0]) } else { ui_text('选择 Relay 发布应用') }
	choices := if app.development_apps.len == 0 { [title] } else { app.development_apps.map(development_app_title(it)) }
	mut rows := [
		label('mcp_heading', '全局 MCP', 0, 34, width - 130, 24, workbench_colors.ink),
		back_button('mcp_back', '返回工作台', width - 130, 34, 130, true),
		label('mcp_description', '连接一次。用 context_get 和 targets_list 查询目标，并在每次调用时传入目标 ID。', 0, 82, width, 13, workbench_colors.ink),
		button(if running { 'mcp_stop' } else { 'mcp_start' }, if running { '关闭 MCP' } else { '开启全局 MCP' }, 0, 124, 170, true, !busy),
	]
	mut details_y := 180.0
	rows << button('mcp_source_open', '授权源码目录…', 0, details_y, width, false, !busy)
	details_y += 48
	rows << label('mcp_default_relay', app.default_relay_caption(), 0, details_y, width, 13, workbench_colors.ink)
	details_y += 36
	if app.environment_id != '' && isnil(app.default_relay) && app.remote_id != '' {
		rows << button('mcp_bind_default_relay', '将此环境绑定为本机 Relay Hub', 0, details_y, width, false, !busy)
		details_y += 48
	}
	if app.environment_id != '' {
		rows << button('mcp_remote_hub_target', '选择此环境作为 MCP Hub 目标', 0, details_y, width, false, !busy && app.server_snapshot.connected && app.server_snapshot.server_id == app.environment_id && app.server_snapshot.projects.any(it.id == app.remote_id))
		details_y += 48
	}
	if app.development_message != '' {
		rows << label('mcp_status', app.development_message, 0, details_y, width, 12, workbench_colors.muted)
		details_y += 34
	}
	if running {

		rows << label('mcp_credentials_note', '连接配置含访问凭据，仅粘贴到受信任的 MCP 客户端。', 0, details_y, width, 12, workbench_colors.ink)
		details_y += 36
		rows << workspace_text('mcp_connection_config', app.development_service.connection_config(), details_y, width, 230)
		details_y += 254
	}
	if running && app.environment_id == '' {
		rows << form_select('mcp_application', title, choices, ui.rect(0, details_y, width - 150, 36), !busy && app.development_apps.len > 0)
		rows << button('mcp_refresh', '刷新应用', width - 135, details_y, 135, false, !busy)
		details_y += 46
		targets := app.development_relay_choices.filter(it.id == app.development_relay_id)
		target_title := if app.development_remote_hub.project_id != '' {
			ui_text('远端专用 MCP Hub')
		} else if targets.len == 1 {
			development_relay_title(targets[0])
		} else {
			ui_text('请选择 Relay')
		}
		choices_relay := app.development_relay_choices.map(development_relay_title(it))
		if app.default_relay_binding.target_id == '' {
			rows << form_select('mcp_relay_target', target_title, choices_relay, ui.rect(0, details_y, width - 150, 36), !busy && choices_relay.len > 0)
			rows << button('mcp_relay_refresh', '加载已保存的 Relay 连接', width - 135, details_y, 135, false, !busy)
		} else {
			if profile := app.default_relay_environment() {
				rows << label('mcp_default_hub', ui_text('远端环境') + ' · ' + profile.name + ' · ' + profile.ssh_host, 0, details_y, width, 13, workbench_colors.ink)
				details_y += 27
			}
			if connection := app.default_relay_connection() {
				rows << label('mcp_default_hub_id', 'Relay Hub · ' + connection.relay_id, 0, details_y, width, 13, workbench_colors.ink)
				details_y += 27
				rows << label('mcp_default_hub_wss', connection.url, 0, details_y, width, 12, workbench_colors.muted)
				details_y += 30
				rows << button('mcp_inspect_ingress', if app.development_ingress_pending { '正在读取回源地址…' } else { '读取远端回源地址' }, 0, details_y, 200, false, !app.development_ingress_pending)
				details_y += 42
				ingress := app.development_ingress
				if ingress.error != '' {
					rows << ui.label('mcp_ingress_error', ui_text(ingress.error), ui.rect(0, details_y, width, 44), ui.TextStyle{size: 12, lines: 2, color: workbench_colors.muted})
					details_y += 46
				} else if ingress.mcp_origin != '' {
					rows << label('mcp_ingress_origins_title', '远端主机上的网关回源地址', 0, details_y, width, 12, workbench_colors.muted)
					rows << workspace_text('mcp_ingress_origins', '/mcp → ' + ingress.mcp_origin + '\n' + 'WebSocket → ' + ingress.relay_origin, details_y + 26, width, 72)
					details_y += 100
				}
			} else {
				rows << label('mcp_default_hub_missing', '找不到绑定的 Relay 连接。', 0, details_y, width, 12, workbench_colors.muted)
				details_y += 27
			}
		}
		if app.default_relay_binding.target_id == '' { details_y += 46 }
		rows << input('mcp_relay_url', app.development_relay_url, if app.default_public_mcp_url() == '' { '公网 HTTPS MCP 地址' } else { app.default_public_mcp_url() }, 0, details_y, width, !busy)
		details_y += 48
		rows << label('mcp_public_setup_title', '公网域名怎么配置', 0, details_y, width, 13, workbench_colors.ink)
		details_y += 27
		for i, tip in [
			'在远端 vhttpd 创建或复用带认证的 Relay Hub，配置 /mcp 转发。本机 Relay 主动连接远端的 WSS 路径。',
			'域名的 A / AAAA 记录指向公网网关。网关配置 HTTPS 证书，把 /mcp 和 Relay 的 WebSocket 路径回源到远端 vhttpd 的 HTTP 监听端口，并允许 WebSocket Upgrade。',
			'配好域名和路由后，在上方填写 https://你的域名/mcp，主机名与 WSS 相同。发布后，用 HTTPS 地址和生成的 Bearer 接入支持 Streamable HTTP 的客户端。',
		] {
			rows << ui.label('mcp_public_setup_${i}', ui_text(tip), ui.rect(0, details_y, width, 57),
				ui.TextStyle{size: 12, color: workbench_colors.muted, lines: 3})
			details_y += 60
		}
		can_publish := !busy && selected.len == 1 && if app.default_relay_binding.target_id != '' {
			!isnil(app.default_relay) && app.default_relay_state == 'registered'
		} else {
			app.development_remote_hub.project_id == '' && targets.len == 1 && app.development_relay_url != ''
		}
		rows << button('mcp_relay_read', '发布 Relay 只读', 0, details_y, 166, false, can_publish)
		rows << button('mcp_relay_edit', '发布 Relay 编辑', 174, details_y, 166, false, can_publish)
		relay_config := app.development_service.relay_config()
		if relay_config != '' || app.development_service.relay_cleanup_pending() {
			rows << button('mcp_relay_revoke', '撤销 Relay 授权', 348, details_y, 146, false, !busy)
		}
		if relay_config != '' {
			rows << workspace_text('mcp_relay_config', relay_config, details_y + 50, width, 230)
		}
		return rows
	}
	return rows
}

fn development_app_title(app host.DevelopmentApplication) string {
	return if app.label == app.id { app.label } else { app.label + ' · ' + app.id }
}

fn development_relay_title(relay host.SharedRelay) string {
	return relay.name + ' · ' + relay.id
}
