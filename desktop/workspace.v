module main

import host
import math
import os
import time
import application_logs
import ui

const workspace_apps_list_id = 'workspace_app_list'

// The selected location/registration owns lifecycle. Application selection is
// independent and never dispatches start/stop/select_project to the host.
enum WorkspacePage {
	environment
	applications
	relay
	configuration
	logs
	variables
}

fn (app &Workshop) workspace_data() host.RuntimeWorkspace {
	return if app.environment_id == '' {
		app.snapshot.workspace
	} else {
		app.remote_snapshot.workspace
	}
}

fn (app &Workshop) workspace_name() string {
	if app.environment_id != '' { return app.remote_name }
	return if app.projects.len > 0 { app.projects[app.selected].name } else { 'vhttpd' }
}

fn (mut app Workshop) reset_workspace() {
	app.workspace_page = .environment
	app.workspace_mcp_message = ''
	app.workspace_application = ''
	app.variable_editor = ApplicationVariableEditor{}
	app.workspace_log_application = ''
	app.workspace_log_search = ''
	app.workspace_log_source = ''
	app.workspace_logs_follow = true
	app.workspace_logs_ready = false
	app.workspace_logs_offset = 0
	app.workspace_logs_text = ''
	app.workspace_logs_layout_pending = false
}

fn (mut app Workshop) handle_workspace_event(event string) bool {
	if event == 'workspace_parent_server' {
		app.open_workspace_parent_server()
		return true
	}
 if app.handle_application_variable_event(event) { return true }
 if event.starts_with('workspace_app_deploy_') {
  app.open_local_application_deployment(event.all_after('workspace_app_deploy_'))
  return true
 }
 if event.starts_with('workspace_app_adopt_') {
  id := event.all_after('workspace_app_adopt_')
  for application in app.workspace_data().applications {
   if application.id != id {continue}
   if application.identity.app_id != '' {app.notice='此应用已有身份，请使用关联源码或更新应用。';return true}
   app.handle_component_event('component_open')
   app.component_name=application.id
   app.component_adopt_engines=application.engines.map(it.id)
   return true
  }
  return true
 }
 if event.starts_with('workspace_app_source_') {
  id := event.all_after('workspace_app_source_')
  for application in app.workspace_data().applications {
   if application.id != id {continue}
   files := ui.open_file_dialog(title:ui_text('选择应用源码中的组件配置'))
   if files.len == 0 {return true}
   source := host.application_source_from_file(files[0]) or {ui_alert('关联本地源码失败',host.application_identity_hint(err.msg()));return true}
   app.link_workspace_source(application,source) or {ui_alert('关联本地源码失败',host.application_identity_hint(err.msg()));return true}
   app.notice='应用源码已关联，更新部署和本地接管将复用此关系。'
  }
  return true
 }
 if event.starts_with('workspace_gateway_') {
  app.open_gateway_editor(event.all_after('workspace_gateway_')) or {
   ui_alert('无法编辑网关路由', host.application_identity_hint(err.msg()))
  }
  return true
 }
 if event.starts_with('workspace_app_update_') {
  id := event.all_after('workspace_app_update_')
  for application in app.workspace_data().applications {
   if application.id != id {continue}
   binding := app.workspace_application_binding(application) or {app.notice=host.application_identity_hint(err.msg());return true}
   if binding.installation_id == '' {app.notice='此应用尚未关联本地源码。';return true}
   source := host.validate_binding_source(binding) or {app.notice=host.application_identity_hint(err.msg());return true}
   app.handle_component_event('component_open')
   app.component_installation_id=binding.installation_id
   app.component_file=source.config_path
   app.component_name=binding.component
   return true
  }
  return true
 }

	if event.starts_with('workspace_tab_') || event.starts_with('workspace_go_') {
		app.workspace_page = match if event.starts_with('workspace_tab_') {
			event.all_after('workspace_tab_')
		} else {
			event.all_after('workspace_go_')
		} {
			'applications' { .applications }
			'relay' { .relay }
			'configuration' { .configuration }
			'logs' { .logs }
			else { .environment }
		}
		app.variable_editor = ApplicationVariableEditor{}
		app.workspace_logs_ready = false
		return true
	}
	if event.starts_with('workspace_application_') {
		app.workspace_application = event.all_after('workspace_application_')
		app.workspace_page = .applications
		return true
	}
	if event.starts_with('workspace_app_logs_') {
		app.workspace_log_application = event.all_after('workspace_app_logs_')
		app.workspace_log_source = ''
		app.workspace_logs_text = ''
		app.workspace_page = .logs
		app.workspace_logs_ready = false
		app.workspace_logs_follow = true
		return true
	}
	match event {
		'workspace_startup_logs' {
			if app.environment_id == '' && app.snapshot.phase == .failed {
				app.open_local_process_logs()
			}
		}
		'workspace_relay_library' {
			app.open_relay_catalog()
			app.shared_picker = true
			app.relay_picker_query = ''
			app.relay_picker_selection = ui.ListState{}
			ui.scroll_to_offset(ui.searchable_list_scroll_id(relay_picker_list_id), 0)
			if app.environment_id == '' || app.catalog_ready() { app.shared_message = '' }
		}
		'workspace_source_runtime', 'workspace_source_relay', 'workspace_source_stdout', 'workspace_source_application' {
			app.workspace_logs_text = ''
			app.workspace_log_source = event.all_after('workspace_source_')
			app.workspace_logs_ready = false
		}
		'workspace_app_back' { app.workspace_application = '' }
		'workspace_relay_logs' {
			app.workspace_logs_text = ''
			app.workspace_page = .logs
			app.workspace_log_source = 'relay'
			app.workspace_log_application = ''
			app.workspace_logs_ready = false
		}
		'workspace_logs_all' {
			app.workspace_logs_text = ''
			app.workspace_log_application = ''
			app.workspace_log_source = ''
			app.workspace_logs_ready = false
		}
		'workspace_logs_search' {
			app.workspace_logs_text = ''
			app.workspace_log_search = ui.text(event)
			app.workspace_logs_ready = false
		}
		'workspace_logs_pause' { app.workspace_logs_follow = false }
		'workspace_logs_follow' {
			app.workspace_logs_follow = true
			app.workspace_logs_ready = false
		}
		else { return false }
	}
	return true
}

fn workspace_text(id string, text string, y f64, width f64, height f64) ui.Element {
	field := ui.text_area(id, text, ui.rect(0, y, width, height), ui.BoxStyle{ bg: workbench_colors.sidebar, radius: 7 }, ui.TextStyle{ size: 12, color: workbench_colors.ink, font_family: workbench_detail_font() })
	return ui.Element{ ...field, readonly: true }
}

fn workbench_tab_layout(element ui.Element, focused string) ui.Element {
	if element.accessibility_role == 'tab' {
		// These text-only tabs use Workbench's bundled font, whose glyphs can
		// be wider than ui's default-font measurement for the inset label.
		caption := element.children[0]
		label := ui.Element{
			...caption
			frame: ui.rect(3, 0, element.frame.width - 6, element.frame.height)
			text_style: ui.TextStyle{...caption.text_style, align: .center, lines: 1}
		}
		box := if element.id == focused {
			workbench_focus_outline(element.box, element.frame.height / 2)
		} else { element.box }
		return ui.Element{...element, box: box, children: [label]}
	}
	return ui.Element{...element, children: element.children.map(workbench_tab_layout(it, focused))}
}

fn workspace_tabs(page WorkspacePage, width f64) !ui.Element {
	mut items := []ui.TabBarItem{}
	for i, id in ['environment', 'applications', 'relay', 'configuration', 'logs'] {
		items << ui.TabBarItem{
			id: id
			label: ui_text_in('workspace-tab', ['运行环境', '应用', 'Relay', '配置', '日志'][i])
			action_id: 'workspace_tab_' + id
		}
	}
	return workbench_pill_tabs('workspace_tab_strip', ui_text('运行环境'), items, page.str(), width, 110)
}

fn workbench_pill_tabs(id string, title string, items []ui.TabBarItem, selected string, width f64, y f64) !ui.Element {
	return workbench_tab_bar(id, title, items, selected, ui.rect(0, y, width,
		ui.tab_bar_height(.pill, .medium)), .pill)
}

fn workbench_tab_bar(id string, title string, items []ui.TabBarItem, selected string, frame ui.Rect, variant ui.TabVariant) !ui.Element {
	tabs := ui.tab_bar(ui.TabBarConfig{
		id: id
		frame: frame
		items: items
		state: ui.TabBarState{selected: selected}
		variant: variant
		fill: variant == .segmented
		min_tab_width: 65
		animate: false
		accessibility_label: title
		theme: ui.ComponentTheme{
			...workbench_component_theme
			background: workbench_colors.paper
			muted: if variant == .segmented { workbench_colors.sidebar } else { workbench_colors.paper }
			foreground: workbench_colors.ink
			muted_foreground: workbench_colors.ink
			primary: workbench_colors.soft_accent
			primary_foreground: workbench_colors.accent
		}
	})!
	return workbench_tab_layout(tabs, workbench_focused_id())
}

fn (app &Workshop) workspace_parent_server() ?host.RemoteServer {
	if app.environment_id == '' || app.remote_server_id == '' { return none }
	for server in app.remote_servers {
		if server.id == app.remote_server_id { return server }
	}
	return none
}

fn (mut app Workshop) open_workspace_parent_server() {
	if !app.show_remote || app.show_servers || app.remote_id == '' || app.server_busy
		|| app.server_snapshot.busy { return }
	server := app.workspace_parent_server() or { return }
	// Both views use the same form fields. Keep the instance ID while the form shows the server.
	app.workspace_server_return_id = app.remote_id
	app.load_server_form(server)
	app.show_servers = true
}

fn runtime_workspace_view(mut app Workshop, width f64, height f64) []ui.Element {
	remote := app.environment_id != ''
	data := app.workspace_data()
	location := if server := app.workspace_parent_server() {
		workbench_breadcrumb('workspace_breadcrumb', ui.rect(0, 21, width, 32), [
			ui.BreadcrumbItem{id: 'server', label: server.name, action_id: 'workspace_parent_server', enabled: !app.server_busy && !app.server_snapshot.busy},
			ui.BreadcrumbItem{id: 'environment', label: app.workspace_name()},
		])
	} else {
		label('workspace_location', app.display_environment_name(), 0, 24, width, 12, workbench_colors.muted)
	}
	has_mcp_target := app.workspace_page == .environment && app.workspace_mcp_target() != none
	mut rows := [location,
		label('workspace_title', app.workspace_name(), 0, 60, width, 26, workbench_colors.ink),
	]
	if !remote && app.snapshot.pid == 0 && data.from_configuration && data.error != ''
		&& app.selected >= 0 && app.selected < app.projects.len && !os.is_file(app.projects[app.selected].config_path) {
		rows << state_notice('workspace_missing_config', '运行环境配置缺失',
			'工作台仍登记着这个环境，但原配置文件已找不到。配置移动后可重新导入，也可以新建运行环境。',
			ui.rect(0, 126, width, 104), 'warning')
		rows << ui.label('workspace_missing_path', app.projects[app.selected].config_path,
			ui.rect(0, 242, width, 44), ui.TextStyle{size:11, color:workbench_colors.muted, lines:2})
		rows << button('missing_config_import', '导入配置…', 0, 304, 130, true, app.can_import_project())
		rows << button('missing_config_new', '新建运行环境…', 142, 304, 154, false, app.can_open_new_project())
		rows << button('workspace_remove_environment', '移除失效登记…', 0, 354, 154, false, !app.removal_busy())
		return rows
	}
	if tabs := workspace_tabs(app.workspace_page, width) {
		rows << tabs
	}
	match app.workspace_page {
		.environment {
			ready := if remote {
				app.remote_snapshot.connected && app.remote_snapshot.instance.ready
			} else {
				app.snapshot.phase == .running
			}
			status := workspace_runtime_status(app)
			rows << state_notice('workspace_runtime_state', 'vhttpd · ' + status.title, status.detail, ui.rect(0, 168, width, 102), status.tone)
			mut controls := []ui.Element{}
			mut access := [scoped_action('profile_environment', '环境凭据…', false,
				!remote || app.server_snapshot.connected)]
			if remote {
				available := !app.remote_snapshot.busy
				if !ready {
					controls << scoped_action('remote_start', '启动运行环境', true, app.can_start_remote_project())
				}
				controls << scoped_action('remote_restart', if app.remote_snapshot.instance.startup_failed() {
					'修复后重试重启'
				} else { '重启运行环境' }, false, available && app.remote_snapshot.instance.manual_restart
					&& !app.remote_upgrade_running() && !app.deployment_running())
				controls << scoped_action('remote_check', '检查生效', false, available)
				access << scoped_action('remote_open', 'Admin UI ↗', ready, available)
			} else {
				stop := if app.snapshot.can_force { 'force' } else { 'stop' }
				pending := app.selected >= 0 && app.selected < app.projects.len
					&& (app.config_statuses[app.projects[app.selected].config_path] or { host.ConfigStatus{} }).pending
				controls << scoped_action('start', '启动运行环境', true, app.local_command_enabled('start'))
				controls << scoped_action(stop, '停止运行环境', false, app.local_command_enabled(stop))
				controls << scoped_action('restart', if pending { '重启并检查生效' } else { '重启运行环境' },
					false, app.local_command_enabled('restart'))
				access << scoped_action('admin', 'Admin UI ↗', false, ready)
				access << scoped_action('folder', '打开工程目录', false, true)
			}
			if has_mcp_target {
				access << app.workspace_mcp_button(78, 0)
			}
			run := action_group('workspace_controls', '运行控制', width, 284, controls)
			rows << run
			tools := action_group('workspace_access', '环境访问', width, run.frame.y + run.frame.height + 12, access)
			rows << tools
			mut y := tools.frame.y + tools.frame.height + 12
			if remote {
				connection := action_group('workspace_connection', '远端管理连接', width, y, [
					scoped_action('remote_edit', '编辑连接…', false, !app.remote_snapshot.busy),
					scoped_action('remote_disconnect', '断开管理连接', false, true),
				])
				rows << connection
				y += connection.frame.height + 12
			}
			rows << workspace_environment_details(app, data, width, y, remote)
		}
		.applications { rows << workspace_applications_view(app,data,width,height,remote) }
		.variables { rows << application_variables_view(app, width) }

		.relay { rows << relay_overview_view(app,width,remote) }

		.configuration {
			rows << label('workspace_configuration_hint', '配置按所属对象组织；发布后在运行环境页检查和重启生效。', 0, 168, width, 12, workbench_colors.muted)
			if scopes := ui.description_list(
				id: 'workspace_configuration_scopes'
				frame: ui.rect(0, 202, width, 150)
				label_fraction: 0.26
				theme: workbench_component_theme
				items: [
					ui.DescriptionItem{ui_text('运行环境配置'), ui_text('监听地址、端口、执行器、管理认证与公共资源。')},
					ui.DescriptionItem{ui_text('应用配置'), ui_text('应用入口、请求管线及数据库/存储等资源绑定。')},
					ui.DescriptionItem{ui_text('Relay 配置'), ui_text('通道端点、认证、自动重连和路由。')},
				]
			) {
				rows << scopes
			}
			path := if remote { app.remote_form().config_path } else { app.projects[app.selected].config_path }
			rows << label('workspace_config_entry', '配置入口：', 0, 364, width, 13, workbench_colors.muted)
			rows << workspace_text('workspace_config_path', path, 394, width, 60)
			actions := if remote {
				[scoped_action('remote_open', '打开配置编辑器 ↗', true, !app.remote_snapshot.busy),
					scoped_action('remote_check', '检查生效', false, !app.remote_snapshot.busy)]
			} else {
				[scoped_action('edit_config', '打开入口配置', true, true),
					scoped_action('details', '查看配置组成', false, true)]
			}
			group := action_group('workspace_config_actions', '运行环境配置', width, 466, actions)
			rows << group
			if !remote {
				rows << config_status_view(app, 0, group.frame.y + group.frame.height + 16, width)
			}
		}
		.logs { rows << workspace_logs_view(mut app, width, height) }
	}
	return rows
}

fn workspace_environment_details(app &Workshop, data host.RuntimeWorkspace, width f64, top f64, remote bool) []ui.Element {
	hint := if remote {
		'重启会短暂影响本运行环境中的全部应用；断开远端管理连接不停止进程。'
	} else {
		'重启会短暂影响本运行环境中的全部应用。'
	}
	mut rows := [label('workspace_lifecycle_hint', hint, 0, top, width, 12, workbench_colors.muted)]
	mut y := top + rows[0].frame.height
	if app.workspace_mcp_message != '' {
		feedback := label('workspace_mcp_feedback', app.workspace_mcp_message, 0, y + 6, width, 12, workbench_colors.ink)
		rows << feedback
		y = feedback.frame.y + feedback.frame.height
	}
	message := if remote {
		if app.remote_message != '' { app.remote_message } else { app.remote_snapshot.message }
	} else if app.notice != '' {
		app.notice
	} else {
		app.snapshot.message
	}
	// The status card already reports the regular successful connection check.
	if message.trim_space() != '' && !(remote && message == '连接正常，整个项目配置已生效。') {
		detail := label('workspace_message', message, 0, y + 6, width, 12, workbench_colors.ink)
		rows << detail
		y = detail.frame.y + detail.frame.height
	}
	if !remote && app.snapshot.phase == .failed {
		action := button('workspace_startup_logs', '查看启动日志', 0, y + 8, 176, false, true)
		rows << action
		y = action.frame.y + action.frame.height
	}

	process := if remote {
		instance := app.remote_snapshot.instance
		version := if instance.version == '' { 'vhttpd' } else { 'vhttpd ' + instance.version }
		if instance.platform == '' { version } else { version + ' · ' + instance.platform }
	} else if app.snapshot.pid > 0 {
		'PID ' + app.snapshot.pid.str() + ' · ' + app.snapshot.executor
	} else {
		'进程尚未启动'
	}
	applications := if data.applications_available() {
		if data.from_configuration {
			'已安装 ' + data.applications.len.str() + ' 个应用 · 本地配置，运行状态未确认'
		} else {
			'已加载 ' + data.applications.len.str() + ' 个应用 · ' + data.checked_at + ' 更新'
		}
	} else if data.error != '' {
		data.error
	} else {
		'运行环境就绪后读取应用列表'
	}
	action := button('workspace_go_applications', '查看承载的应用', 0, 0, 176, false, true)
	action_width := math.min(width - 24, workspace_action_width(action))
	inline := width - 24 - action_width >= 248
	text_width := width - 24 - if inline { action_width + 16 } else { 0.0 }
	card := ui.view('workspace_environment_details', ui.rect(0, y + 14, width, if inline { 72.0 } else { 110.0 }),
		ui.BoxStyle{bg: workbench_colors.sidebar, radius: 8}, [
			label('workspace_process', process, 12, 10, text_width, 13, workbench_colors.ink),
			label('workspace_app_count', applications, 12, 35, text_width, 12, workbench_colors.muted),
			workbench_action_frame(action, ui.rect(if inline { width - 12 - action_width } else { 12.0 },
				if inline { 19.0 } else { 64.0 }, action_width, action.frame.height)),
		])
	rows << card
	y = card.frame.y + card.frame.height + 16
	rows << ui.view('workspace_removal_divider', ui.rect(0, y, width, 1),
		ui.BoxStyle{bg: workbench_colors.line}, [])
	remove := button('workspace_remove_environment', '移除运行环境…', 0, y + 13, 180, false, !app.removal_busy())
	rows << remove
	if remote {
		rows << remote_access_notice(app, width, remove.frame.y + remove.frame.height + 18)
	}
	return rows
}

// Keep the application selector visible while inspecting a detail. Selection
// changes only the right pane and never changes the owning runtime/project.
fn (app &Workshop) selected_workspace_application(data host.RuntimeWorkspace) string {
 if data.applications.any(it.id == app.workspace_application) { return app.workspace_application }
 return if data.applications.len > 0 {data.applications[0].id} else {''}
}

fn workspace_action_width(action ui.Element) f64 {
	return math.max(action.frame.width, workbench_action_width(workbench_font_layout(action)))
}

fn workspace_action_row(actions []ui.Element, width f64, start_x f64, start_y f64) ([]ui.Element, f64) {
	mut result := []ui.Element{cap: actions.len}
	mut x := start_x
	mut y := start_y
	for action in actions {
		button_width := math.min(width, workspace_action_width(action))
		if x > start_x && x + button_width > width + 0.01 {
			x = start_x
			y += action.frame.height + 10
		}
		result << workbench_action_frame(action, ui.rect(x, y, button_width, action.frame.height))
		x += button_width + 12
	}
	return result, y + actions.last().frame.height
}

fn is_gateway_application(application host.RuntimeApplication) bool {
	return application.builtin_entry == 'builtin:acme'
		&& (application.engines.any(it.kind == 'proxy')
		|| application.pipelines.any(it.egress.starts_with('listener:') || it.id.contains('.route')))
}

fn workspace_applications_view(app &Workshop, data host.RuntimeWorkspace, width f64, height f64, remote bool) []ui.Element {
 list_width := if width >= 620 {174.0} else {144.0}
 detail_x := list_width+24
 detail_width := width-detail_x
 pane_height := if height > 730 {height-238} else {492.0}
 selected := app.selected_workspace_application(data)
 mut rows := [label('workspace_apps_hint','应用共用当前 vhttpd 进程；选择应用查看监听、资源和日志。',0,168,width,12,workbench_colors.muted)]
 mut items := []ui.ListItem{}
 for application in data.applications {
  ports := application.listeners.filter(!it.control).map(
   (if it.protocol == 'websocket' { 'WS' } else { it.protocol }) + ' :' + it.port.str()).join(' · ')
  title := if application.label != '' {application.label} else {application.id}
  items << ui.ListItem{id: 'workspace_application_'+application.id, title: title, description: if is_gateway_application(application) {ui_text('HTTPS 网关')} else if application.builtin_entry != '' {application.builtin_entry} else {ports}}
 }
 mut selector := [label('workspace_apps_count',if data.applications_available() {'应用实例 · '+data.applications.len.str()} else {'应用实例 · 未确认'},10,14,list_width-20,12,workbench_colors.muted),
  button('application_new_open','新建应用…',10,pane_height-94,list_width-20,true,!app.server_busy),
  button('component_open','安装已有应用…',10,pane_height-48,list_width-20,false,!app.server_busy)]
 if items.len > 0 {
  if list := workbench_item_list(workspace_apps_list_id, ui_text('应用'),
   ui.rect(6,46,list_width-12,pane_height-154), items, 'workspace_application_'+selected) {
   selector << list
  }
 }
 rows << ui.view('workspace_app_selector',ui.rect(0,210,list_width,pane_height),ui.BoxStyle{bg:workbench_colors.sidebar,radius:8},selector)
 mut details := []ui.Element{}
 mut detail_height := pane_height
 if !data.applications_available() {
  details << state_notice('workspace_apps_unknown','应用列表尚未确认',if data.error!='' {data.error} else {'请先启动或连接运行环境。'},ui.rect(0,0,detail_width,130),'info')
 } else if data.applications.len == 0 {
  details << label('workspace_apps_empty','当前运行环境未声明业务应用。',0,12,detail_width,13,workbench_colors.muted)
 } else {
  for application in data.applications {
   if application.id != selected {continue}
   title := if application.label!='' {application.label} else {application.id}
   mut header_actions := [button('workspace_app_variables_'+application.id,ui_text('变量管理…'),0,0,76,false,can_manage_application_variables(application))]
   if !remote && (application.builtin_entry == '' || application.identity.app_id != '') {
    header_actions << button('workspace_app_deploy_'+application.id,ui_text('部署…'),0,0,76,true,application.identity.app_id != '' && application.identity_error == '' && !app.server_busy && !app.server_snapshot.busy && !app.deployment_running())
   }
   if is_gateway_application(application) {
    header_actions << button('workspace_gateway_'+application.id,ui_text('编辑路由…'),0,0,92,false,application.identity.installation_id!='' && !app.removal_busy())
   }
   header_actions << button('workspace_app_logs_'+application.id,ui_text('日志'),0,0,76,false,true)
   heading := label('workspace_application_name',title,0,0,detail_width,22,workbench_colors.ink)
   mut actions_width := f64(header_actions.len - 1) * 12
   for action in header_actions {
    actions_width += workspace_action_width(action)
   }
   share_row := math.ceil(workbench_label_width(title, workbench_font_layout(heading).text_style)) + 16 + actions_width <= detail_width
   title_width := if share_row { detail_width - actions_width - 16 } else { detail_width }
   details << ui.Element{...heading, frame: ui.Rect{...heading.frame, width: title_width}}
   details << label('workspace_application_id','应用标识：'+application.id,0,42,detail_width,12,workbench_colors.muted)
   header_row, header_bottom := workspace_action_row(header_actions, detail_width,
    if share_row { detail_width - actions_width } else { 0.0 }, if share_row { 0.0 } else { 75.0 })
   details << header_row
   binding := app.workspace_application_binding(application) or {host.ApplicationBinding{}}
   mut lines := [ui_text('所属运行环境：')+app.workspace_name()]
   if data.from_configuration {
    lines << ['',ui_text('来源：本地配置；运行状态未确认。')]
    if data.error != '' {lines << ui_text(data.error)}
   }
   if application.identity.app_id != '' {
    lines << ['',ui_text('应用身份：')+application.identity.app_id,ui_text('安装身份：')+application.identity.installation_id,ui_text('已部署版本：')+application.identity.version]
   }
   if application.identity_error != '' {lines << ['',ui_text('应用身份读取失败，请检查 app.json 和安装记录。')]}
   if application.builtin_entry != '' {lines << ['',ui_text('内置模块')+' · '+application.builtin_entry]}
   if application.builtin_entry != '' && application.identity.app_id == '' {
    lines << ui_text('此实例由环境配置管理。请在变量管理中配置凭据。')
   } else if binding.installation_id != '' {
    lines << [ui_text('本地源码：')+binding.source.workdir]
   } else {lines << ['',ui_text('此应用尚未关联本地源码。')]}
   if application.builtin_entry == '' || application.listeners.len > 0 {lines << ['',ui_text('监听入口')]}
   for l in application.listeners {
       if l.control { continue }
       endpoint := if l.transport == 'internal' { 'internal' } else { '${l.host}:${l.port}' }
       lines << '${l.protocol} · ${endpoint} · ${l.id}'
   }
   lines << ['',ui_text('执行器')]
   for e in application.engines {lines << e.id+' · '+e.kind}
   lines << ['',ui_text('资源绑定')]
   for r in application.resources {lines << r.id+' · '+r.kind}
   if application.resources.len==0 {lines << ui_text('未声明资源绑定')}
   if application.builtin_entry == '' || application.pipelines.len > 0 {lines << ['',ui_text('请求管线')]}
   for p in application.pipelines {lines << p.id+' · '+p.ingress+' → '+p.egress}
   footer_actions := [
    button('workspace_app_update_'+application.id,ui_text('更新应用…'),0,0,76,false,binding.installation_id != ''),
    button(if application.identity.installation_id == '' {'workspace_app_adopt_'+application.id} else {'workspace_app_source_'+application.id},ui_text(if application.identity.installation_id == '' {'迁移旧安装身份…'} else if binding.installation_id == '' {'关联本地源码…'} else {'更换源码位置…'}),0,0,76,false,true),
    button('workspace_uninstall_'+application.id,ui_text(if app.removal_sequence > 0 {'正在处理…'} else {'卸载应用…'}),0,0,76,false,!app.removal_busy() && application.identity.installation_id != '' && application.identity_error == ''),
   ]
   mut footer_row := []ui.Element{}
   mut footer_height := 0.0
   if application.builtin_entry == '' || application.identity.installation_id != '' {
    footer_row, footer_height = workspace_action_row(footer_actions, detail_width, 0, 0)
   }
   content_y := math.max(80.0, header_bottom + 14)
   mut extra_height := 0.0
   mut tools := []ui.Element{}
   if !remote && application.builtin_entry == '' {
    enabled := application.engines.any(it.kind == 'vjsx') && !app.removal_busy()
    group := action_group('workspace_app_debug', '远端调试 / 本地接管', detail_width, 0, [
     scoped_action('takeover_open', '本地接管…', false, enabled),
     scoped_action('takeover_database_open', '数据库 Relay…', false, enabled),
    ])
    tools << group
    extra_height = group.frame.height + 14
   }
   content_height := math.max(180.0, pane_height - content_y - footer_height - extra_height - 58)
   details << workspace_text('workspace_application_details',lines.join('\n'),content_y,detail_width,content_height)
   mut footer_y := content_y + content_height + 14
   for group in tools {
    details << ui.Element{...group, frame: ui.Rect{...group.frame, y: footer_y}}
    footer_y += extra_height
   }
   for action in footer_row {
    details << ui.Element{...action, frame: ui.Rect{...action.frame, y: footer_y + action.frame.y}}
   }
   scope_y := footer_y + footer_height + 12
   details << ui.label('workspace_application_scope','启停和升级由运行环境统一管理。',ui.rect(0,scope_y,detail_width,32),ui.TextStyle{size:11,color:workbench_colors.muted,lines:2})
   detail_height = scope_y + 32
  }
 }
 rows << ui.view('workspace_app_detail',ui.rect(detail_x,210,detail_width,detail_height),ui.BoxStyle{transparent:true},details)
 return rows
}

fn workspace_event_line(event host.RuntimeEvent) string {
	f := event.fields
	return time.unix(event.at_unix).utc_to_local().hhmmss() + '  ' + event.kind + '  ' + f['method'] + ' ' + f['path'] + '  ' + f['status'] +
		if f['listener_id'] != '' { '  listener=' + f['listener_id'] } else { '' } +
		if f['pipeline_id'] != '' { '  pipeline=' + f['pipeline_id'] } else { '' } +
		if f['duration_ms'] != '' { '  ' + f['duration_ms'] + ' ms' } else { '' } +
		if f['observation_id'] != '' { '  ' + f['observation_id'] } else { '' } +
		if f['message'] != '' { '  ' + f['message'] } else { '' } +
		if f['error'] != '' { '  ' + f['error'] } else { '' }
}

fn application_log_lines(data host.RuntimeWorkspace, app_id string, source string) []string {
	if error := data.application_logs_errors[app_id] { return [ui_text(error)] }
	batch := data.application_logs[app_id] or { return [ui_text('应用日志尚未读取；不会显示其他应用或进程输出。')] }
	mut lines := []string{}
	if batch.dropped > 0 { lines << ui_text('当前窗口未显示较早的 ${batch.dropped} 条记录，可查看本应用独立日志文件。') }
	for record in batch.records {
		if record.app_id != app_id { continue }
		if source == 'runtime' && record.source != 'request' { continue }
		if source == 'stdout' && record.source != 'console' { continue }
		if source == 'relay' && record.source != 'relay' { continue }
		lines << application_log_line(record)
	}
	if lines.len == 0 { lines << ui_text('本应用暂无此来源的日志。') }
	return lines
}

fn application_log_line(record application_logs.Record) string {
	return time.unix(record.at_unix).utc_to_local().hhmmss() + '  ['+record.app_id+'] '+record.level.to_upper()+' '+record.source+'  '+record.message +
		if record.request_id != '' {'\n    request='+record.request_id} else {''} +
		if record.trace_id != '' {'  trace='+record.trace_id} else {''} +
		if record.engine_id != '' {'  engine='+record.engine_id} else {''} +
		if record.pipeline_id != '' {'  pipeline='+record.pipeline_id} else {''}
}

fn workspace_log_source_tabs(app &Workshop, width f64, request_filter_active bool) !ui.Element {
	application := app.workspace_log_application != ''
	mut sources := [
		ui.TabBarItem{id: 'runtime', label: ui_text(if application { '请求记录' } else { '运行事件' }), action_id: 'workspace_source_runtime'},
		ui.TabBarItem{id: 'relay', label: 'Relay', action_id: 'workspace_source_relay'},
	]
	if app.environment_id == '' || application {
		sources << ui.TabBarItem{id: 'stdout', label: ui_text(if application { '应用输出' } else { '进程输出' }), action_id: 'workspace_source_stdout'}
	}
	if !request_filter_active {
		sources << ui.TabBarItem{id: 'application', label: ui_text(if application { '全部日志' } else { '应用汇总' }), action_id: 'workspace_source_application'}
	}
	selected := if app.workspace_log_source == '' {
		if application { 'application' } else { 'runtime' }
	} else { app.workspace_log_source }
	return workbench_pill_tabs('workspace_source_tabs', ui_text('日志来源'), sources, selected, width, 296)
}

fn workspace_logs_view(mut app Workshop, width f64, height f64) []ui.Element {
	data := app.workspace_data()
	batch := data.application_logs[app.workspace_log_application] or { application_logs.Snapshot{} }
	file_visible := app.workspace_log_application != '' && batch.file != ''
	upgrade_visible := app.workspace_log_application != '' && data.application_logs_unsupported
	header_visible := file_visible || upgrade_visible
	request_filter_active := app.workspace_log_application == '' && app.workspace_log_source == 'stdout' && app.snapshot.log_filter != ''
	mut lines := []string{}
	if app.workspace_log_application != '' {
		lines = application_log_lines(data,app.workspace_log_application,app.workspace_log_source)
	} else if app.workspace_log_source == 'application' {
		if all_batch := data.application_logs['*'] {
			lines = all_batch.records.map(application_log_line(it))
		} else { lines << ui_text('结构化应用日志接口不可用，请更新运行包或检查连接。') }
	} else if app.workspace_log_source == 'relay' {
		lines << app.relay_process_logs().split_into_lines()
		for e in data.relay.data.diagnostics.events { lines << relay_event_line(e) }
		for e in data.events {
			if data.applications.any(it.listeners.any(it.protocol == 'websocket') && it.owns_event(e)) { lines << workspace_event_line(e) }
		}
	} else if app.workspace_log_source == 'stdout' && app.environment_id == '' {
		lines = app.snapshot.logs.split_into_lines()
	} else {
		for e in data.events {
			if app.workspace_log_application != '' && !data.applications.any(it.id == app.workspace_log_application && it.owns_event(e)) {
				continue
			}
			lines << workspace_event_line(e)
		}
	}
	if app.workspace_log_search != '' {
		lines = lines.filter(it.to_lower().contains(app.workspace_log_search.to_lower()))
	}
	candidate_text := if lines.len > 0 {
		lines.join('\n')
	} else {
		ui_text('暂无匹配日志。应用日志按明确的应用/监听/管线标识筛选；无法归属的日志保留在运行环境日志中。')
	}
	// Pause when the reader scrolls upward. Updating log data must not steal
	// their reading position; Resume explicitly returns to the latest output.
	offset := ui.scroll_offset('workspace_logs')
	if app.workspace_logs_ready && app.workspace_logs_follow && !app.workspace_logs_layout_pending && offset + 4 < app.workspace_logs_offset {
		app.workspace_logs_follow = false
	}
	app.workspace_logs_offset = offset
	text := if !app.workspace_logs_follow && app.workspace_logs_text != '' {
		app.workspace_logs_text
	} else {
		candidate_text
	}
	app.workspace_logs_layout_pending = app.workspace_logs_text != text
	app.workspace_logs_text = text
	if app.workspace_logs_follow { ui.scroll_to_offset('workspace_logs', 1000000000) }
	app.workspace_logs_ready = true
	mut rows := [
		label('workspace_logs_scope', if app.workspace_log_application == '' {
			'运行环境日志 · ' + if app.workspace_log_source == 'relay' {
				'Relay'
			} else if app.workspace_log_source == 'application' {
				ui_text('全部应用结构化日志')
			} else if app.workspace_log_source == 'stdout' {
				if app.snapshot.log_filter != '' {
					ui_text('请求 ') + app.snapshot.log_filter
				} else {
					ui_text('本地进程输出')
				}
			} else {
				ui_text('全部应用运行事件')
			}
		} else {
			'应用日志 · ' + app.workspace_log_application
		}, 0, 168, width - 154, 13, workbench_colors.ink),
		button('workspace_logs_all', if app.workspace_log_application != '' { '环境日志' } else { '全部应用' }, width - 142, 162, 142, false, true),
		input('workspace_logs_search', app.workspace_log_search, '搜索日志', 0, 204, if request_filter_active { width - 154 } else { width }, true),
		button(if app.workspace_logs_follow {
			'workspace_logs_pause'
		} else {
			'workspace_logs_follow'
		}, if app.workspace_logs_follow { '暂停跟随' } else { '回到底部并跟随' }, width - 168, 248, 168, !app.workspace_logs_follow, true),
		label('workspace_logs_status', if app.workspace_logs_follow {
			'自动滚动 · 向上翻阅可暂停'
		} else {
			'跟随已暂停 · 新日志继续接收'
		}, 0, 252, width - 180, 12, workbench_colors.muted),
		workspace_text('workspace_logs', text, if header_visible {380.0} else {344.0}, width, if height > 730 {
			height - if header_visible {424} else {388}
		} else {
			if header_visible {296.0} else {332.0}
		}),
		label('workspace_logs_source', if data.error != '' {
			data.error
		} else if app.workspace_log_application != '' && data.application_logs_errors[app.workspace_log_application] != '' {
			data.application_logs_errors[app.workspace_log_application]
		} else if app.workspace_log_application != '' && batch.storage_error != '' {
			'应用日志落盘失败：'+batch.storage_error
		} else if data.events_error != '' {
			data.events_error
		} else {
			if app.workspace_log_application != '' { '每应用显示最近 256 条；独立文件轮转保留，重启后加载历史。未归属输出仅在环境日志显示。' } else { '每 3 秒刷新。当前显示环境级运行事件；应用业务输出请进入应用日志。' }
		}, 0, if height > 730 { height - 28 } else { 696.0 }, width, 11, workbench_colors.muted),
	]
	if tabs := workspace_log_source_tabs(app, width, request_filter_active) {
		rows << tabs
	}

	if file_visible {
		file_field := input('workspace_log_file',batch.file,'日志文件',0,336,width,true)
		rows << ui.Element{...file_field,readonly:true,accessibility_label:'本应用日志文件'}
	}
	if upgrade_visible {
		rows << button('runtime','升级运行环境…',0,336,180,true,!app.server_busy && !app.runtime_busy)
	}

	if request_filter_active {
		rows << button('all_logs', '全部输出', width - 142, 204, 142, false, true)
	}
	return rows
}

fn (mut app Workshop) focus_request_logs() {
	app.set_environment('')
	app.show_remote = false
	app.show_servers = false
	app.show_runtime = false
	app.show_shared_relays = false
	app.show_deployment = false
	app.close_auxiliary_project_views()
	app.open_local_process_logs()
}

fn (mut app Workshop) open_local_process_logs() {
	app.workspace_page = .logs
	app.workspace_log_source = 'stdout'
	app.workspace_log_application = ''
	app.workspace_log_search = ''
	app.workspace_logs_follow = true
	app.workspace_logs_ready = false
	app.workspace_logs_text = ''
}

fn (app &Workshop) relay_process_logs() string {
	if app.environment_id == '' {return if app.snapshot.logs == '' {ui_text('暂无本地进程输出。')} else {app.snapshot.logs}}
	if app.server_snapshot.server_id != app.environment_id || app.server_snapshot.relay_logs_project != app.remote_snapshot.profile_id {return ui_text('等待所选远端环境的进程日志…')}
	if !app.server_snapshot.connected {return ui_text('SSH 已断开，进程日志状态未确认。')}
	if app.server_snapshot.relay_logs_error != '' {return ui_text(app.server_snapshot.relay_logs_error)}
	return if app.server_snapshot.relay_logs == '' {ui_text('暂无进程输出。')} else {app.server_snapshot.relay_logs}
}

fn (app &Workshop) workspace_config_path() string {
 if app.environment_id != '' { return app.remote_form().config_path }
 if app.selected >= 0 && app.selected < app.projects.len { return app.projects[app.selected].config_path }
 return ''
}

fn (app &Workshop) link_workspace_source(application host.RuntimeApplication, source host.Project) ! {
 path := app.workspace_config_path()
 if path == '' { return error('无法确定运行环境配置路径，请重新连接运行环境。') }
 host.associate_application_source(app.environment_id, if app.environment_id != '' {app.remote_id} else {''}, path, application, source)!
}

fn (app &Workshop) workspace_application_binding(application host.RuntimeApplication) !host.ApplicationBinding {
 path := app.workspace_config_path()
 if path == '' {return host.ApplicationBinding{}}
 return host.binding_for_application(app.environment_id,path,application)
}
