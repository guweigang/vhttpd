module main

import host
import ui

// Menu commands are revalidated on dispatch. The menu's displayed state is
// never authority to start an action after its project/connection has changed.
fn menu_row(action string, title string, enabled bool, shortcut string) ui.MenuItem {
	return ui.MenuItem{id: 'menu:' + action, title: title, enabled: enabled, shortcut: shortcut}
}

fn (app &Workshop) can_open_new_project() bool {
	return !app.creating && if app.environment_id != '' { !app.server_busy && !app.remote_snapshot.busy } else {
		!app.runtime_busy && !app.restart_after && app.snapshot.sequence >= app.sequence
	}
}

fn (app &Workshop) can_import_project() bool {
	return !app.new_project && app.can_open_new_project()
}

fn (app &Workshop) local_command_enabled(action string) bool {
	if app.creating || app.new_project || app.environment_id != '' || app.projects.len == 0 || app.selected < 0 || app.selected >= app.projects.len { return false }
	s := app.snapshot
	status := app.config_statuses[app.projects[app.selected].config_path] or { host.ConfigStatus{} }
	return match action {
		'start' { s.pid == 0 && s.phase !in [.starting, .stopping] }
		'stop' { (s.pid != 0 || s.phase in [.starting, .stopping]) && !s.can_force && s.phase != .stopping }
		'force' { s.can_force }
		'restart', 'apply_restart', 'check_config', 'admin' { s.phase == .running }
		'config_diff' { status.pending || status.state == .unavailable || status.recovery_available }
		'history_open' { status.recovery_available }
		'folder', 'details', 'overview', 'applications', 'relay', 'configuration', 'logs' { !app.new_project }
		'deploy_open' { s.phase !in [.starting, .stopping] }
		else { false }
	}
}

fn menu_button_enabled(element ui.Element, action string) bool {
	if !element.enabled || element.hidden { return false }
	if (element.kind == .button || element.button_behavior) && (element.id == action || element.action_id == action) { return true }
	for child in element.children { if menu_button_enabled(child, action) { return true } }
	return false
}

fn menu_focused_element(root ui.Element, id string) ?ui.Element {
	if root.hidden || !root.enabled { return none }
	if root.id == id && root.kind in [.text_field, .text_area] { return root }
	for child in root.children { if found := menu_focused_element(child, id) { return found } }
	return none
}

fn edit_menu_rows_for(field_opt ?ui.Element, has_selection bool) []ui.MenuItem {
	mut writable := false
	mut exportable := false
	mut focused := false
	if field := field_opt {
		focused = true
		writable = !field.readonly
		exportable = !field.secure && has_selection
	}
	return [menu_row('edit_cut', '剪切', writable && exportable, 'cmd+x'),
		menu_row('edit_copy', '复制', exportable, 'cmd+c'),
		menu_row('edit_paste', '粘贴', writable, 'cmd+v'),
		menu_row('edit_all', '全选', focused, 'cmd+a')]
}

fn edit_menu_rows(root ui.Element) []ui.MenuItem {
	return edit_menu_rows_for(menu_focused_element(root, ui.focused_id()), menu_text_has_selection())
}

fn (app &Workshop) workbench_menus(root ui.Element) []ui.Menu {
	available := !app.creating
	local := app.environment_id == ''
	mut choices := []ui.MenuItem{}
	if local {
		for i, project in app.projects {
			choices << ui.MenuItem{...menu_row('project_${i}', project.name, !app.new_project && available, ''), checked: i == app.selected}
		}
	} else {
		for profile in app.environment_profiles() {
			choices << ui.MenuItem{...menu_row('remote_select_' + profile.id, profile.name, !app.remote_snapshot.busy && !app.server_busy && available, ''), checked: profile.id == app.remote_id}
		}
	}
	if choices.len == 0 { choices << menu_row('no_projects', '此位置暂无运行环境', false, '') }
	mut environments := []ui.MenuItem{}
	for choice in app.environment_choices() {
		environments << ui.MenuItem{...menu_row('environment:' + choice.id, choice.title, app.can_switch_environment(), ''), checked: choice.id == app.environment_id}
	}
	mut selected := ''
	if local && app.projects.len > 0 && app.selected >= 0 && app.selected < app.projects.len { selected = app.projects[app.selected].name }
	if !local { for profile in app.environment_profiles() { if profile.id == app.remote_id { selected = profile.name } } }
	remote_controls := if !local && selected != '' { ui.screen(workbench_colors.paper, remote_instances_view(app, 708)) } else { ui.screen(workbench_colors.paper, []) }
	can_remote := available && !app.server_busy && !app.remote_snapshot.busy && selected != ''
	can_view := available && !app.new_project && selected != ''
	mut file_items := [
		menu_row('new', '新建运行环境…', !app.new_project && app.can_open_new_project(), 'cmd+n'),
		menu_row('import', if local { '导入运行配置…' } else { '导入远端运行环境…' }, available && app.can_import_project(), 'cmd+o'),
		ui.menu_separator(),
		menu_row('folder', '打开工程目录', app.local_command_enabled('folder'), ''),
		menu_row('deploy_open', '部署工程到远端…', app.local_command_enabled('deploy_open'), ''),
	]
	$if !macos { file_items << [ui.menu_separator(), menu_row('quit', '退出工作台', available, 'cmd+q')] }
	stop := if local && app.snapshot.can_force { 'force' } else { 'stop' }
	language_items := [
		ui.MenuItem{...menu_row('language:auto', '跟随系统', true, ''), checked: workbench_language_preference == 'auto'},
		ui.MenuItem{...menu_row('language:zh-CN', '简体中文', true, ''), checked: workbench_language_preference == 'zh-CN'},
		ui.MenuItem{...menu_row('language:en', 'English', true, ''), checked: workbench_language_preference == 'en'},
	]
	appearance_items := [
		ui.MenuItem{...menu_row('appearance:system', '跟随系统', true, ''), checked: workbench_appearance_mode == .system},
		ui.MenuItem{...menu_row('appearance:light', '浅色', true, ''), checked: workbench_appearance_mode == .light},
		ui.MenuItem{...menu_row('appearance:dark', '深色', true, ''), checked: workbench_appearance_mode == .dark},
	]
	mut view_items := []ui.MenuItem{}
	for i, action in ['overview', 'applications', 'relay', 'configuration', 'logs'] {
		title := ['运行环境总览', '应用', 'Relay', '配置', '运行日志'][i]
		view_items << ui.MenuItem{...menu_row(action, title, can_view, ''), checked: can_view && app.workspace_menu_visible() && int(app.workspace_page) == i}
	}
	view_items << [ui.menu_separator(),
		menu_row('config_diff', '待生效配置差异', app.local_command_enabled('config_diff'), ''),
		menu_row('history_open', '已生效版本历史', app.local_command_enabled('history_open'), ''),
		ui.menu_separator(), ui.submenu('外观', appearance_items), ui.submenu('Language / 语言', language_items)]
	mut menus := [
		ui.Menu{title: '文件', items: file_items},
		ui.Menu{title: '编辑', items: edit_menu_rows(root)},
		ui.Menu{title: '运行环境', items: [
			ui.submenu('选择本机或服务器', environments),
			ui.submenu('选择运行环境', choices), ui.menu_separator(),
			menu_row(if local { 'start' } else { 'remote_start' }, '启动运行环境', if local { app.local_command_enabled('start') } else { can_remote && menu_button_enabled(remote_controls, 'remote_start') }, ''),
			menu_row(stop, if stop == 'force' { '强制停止运行环境…' } else { '停止运行环境' }, local && app.local_command_enabled(stop), ''),
			menu_row(if local { 'restart' } else { 'remote_restart' }, '重启并检查生效', if local { app.local_command_enabled('restart') } else { can_remote && menu_button_enabled(remote_controls, 'remote_restart') }, ''),
			menu_row(if local { 'check_config' } else { 'remote_check' }, '检查生效', if local { app.local_command_enabled('check_config') } else { can_remote && menu_button_enabled(remote_controls, 'remote_check') }, ''),
			ui.menu_separator(), menu_row(if local { 'admin' } else { 'remote_open' }, '打开 Admin UI', if local { app.local_command_enabled('admin') } else { can_remote && menu_button_enabled(remote_controls, 'remote_open') }, ''),
		]},
		ui.Menu{title: '查看', items: view_items},
		ui.Menu{title: '管理', items: [
			menu_row('server_home', '连接与服务器…', available, ''),
			menu_row('runtime', '管理运行包…', available, 'cmd+,'),
			ui.menu_separator(), menu_row('mcp_settings', '模型开发 · MCP…', available, ''),
		]},
		ui.Menu{title: '帮助', items: [menu_row('help', '使用说明', true, ''), menu_row('shortcuts', '快捷键说明', true, ''), ui.menu_separator(), menu_row('desktop_updates', '检查更新…', available, ''), menu_row('about', '关于 vhttpd workbench', true, '')]},
	]
	$if macos { menus.insert(menus.len - 1, ui.Menu{title: '窗口', items: [menu_row('minimize', '最小化', true, 'cmd+m'), menu_row('zoom', '缩放', true, ''), menu_row('fullscreen', '进入 / 退出全屏', true, 'ctrl+cmd+f')]}) }

	return localize_menus(menus)
}

fn (app &Workshop) workspace_menu_visible() bool {
	return !app.show_runtime && !app.show_servers && !app.show_shared_relays && !app.show_deployment
		&& !app.show_details && !app.show_config_diff && !app.show_history && !app.show_history_diff
		&& !app.show_rollback && !app.show_component_install && !app.show_development && !app.show_takeover
		&& (app.environment_id == '' || (app.remote_snapshot.connected && !app.remote_edit_connection
			&& app.remote_snapshot.profile_id == app.remote_id
			&& same_remote_connection(app.remote_form(), app.remote_connected_form)))
}

fn menu_find(items []ui.MenuItem, id string) ?ui.MenuItem {
	for item in items {
		if item.id == id { return item }
		if item.items.len > 0 { if found := menu_find(item.items, id) { return if item.enabled { found } else { ui.disabled(found) } } }
	}
	return none
}

fn (mut app Workshop) refresh_workbench_menus(root ui.Element) {
	$if macos { if C.vhttpd_workbench_menu_tracking() != 0 { return } }
	menus := app.workbench_menus(root)
	if menus == app.declared_menus { return }
	app.declared_menus = menus
	ui.set_menu_bar(menus)
	configure_platform_menus()
	app.refresh_workbench_tray()
}

fn (mut app Workshop) menu_overview() {
	app.new_project = false
	app.show_details = false
	app.show_config_diff = false
	app.show_history = false
	app.show_history_diff = false
	app.show_rollback = false
	app.show_runtime = false
	app.show_deployment = false
	app.show_shared_relays = false
	app.show_development = false
	app.show_component_install = false
	app.close_auxiliary_project_views()
	app.show_servers = false
	app.show_remote = app.environment_id != ''
	app.remote_edit_connection = false
}

fn (mut app Workshop) menu_workspace_page(action string) {
	app.menu_overview()
	app.workspace_page = match action {
		'applications' { .applications }
		'relay' { .relay }
		'configuration' { .configuration }
		'logs' { .logs }
		else { .environment }
	}
	if action == 'logs' {
		app.workspace_log_application = ''
		app.workspace_log_source = ''
		app.workspace_logs_text = ''
	}
	app.workspace_logs_ready = false
}

fn handle_workbench_menu(event string) bool {
	if !event.starts_with('menu:') { return false }
	mut app := unsafe { workshop }
	if (app.component_deploy_connection_active() || app.remote_connection_edit_active() || app.server_monitor_open())
		&& !event.starts_with('menu:edit_') && event != 'menu:quit' { return true }
	menus := app.workbench_menus(build_window())
	mut allowed := false
	for menu in menus { if item := menu_find(menu.items, event) { allowed = item.enabled; break } }
	if !allowed { return true }
	action := event['menu:'.len..]
	if action.starts_with('appearance:') {
		if mode := ui.component_theme_mode_from_name(action.all_after('appearance:')) {
			choose_workbench_appearance(mode)
		}
		return true
	}
	if action != 'about' && action !in ['help', 'shortcuts', 'minimize', 'zoom', 'fullscreen'] && !action.starts_with('edit_') && !action.starts_with('language:') { app.about_open = false }
	if app.desktop_update_open && action != 'desktop_updates'
		&& action !in ['about', 'help', 'shortcuts', 'minimize', 'zoom', 'fullscreen']
		&& !action.starts_with('language:') && !action.starts_with('edit_') {
		app.desktop_update_open = false
	}
	if action.starts_with('language:') { choose_language(action.all_after('language:')); return true }
	if action.starts_with('edit_') { menu_text_edit(action.all_after('edit_')); ui.refresh(); return true }
	if action.starts_with('environment:') {
		app.reload_remote_profiles()
		app.open_environment_projects(action.all_after('environment:'))
		ui.refresh()
		return true
	}
	match action {
		'overview', 'applications', 'relay', 'configuration', 'logs' {
			app.menu_workspace_page(action)
			ui.refresh()
		}
		'config_diff', 'history_open' { app.menu_overview(); handle_event(action) }
		'help' { ui_alert('使用说明', '选择本地或远端位置 → 选择 vhttpd 运行环境 → 查看应用、Relay、配置和日志。\n\n配置在 Admin UI 编辑、校验和发布；发布后回到工作台，重启并检查整个项目生效。\n\n远端服务器通过 SSH 连接，密码仅用于本次会话。一个运行环境可承载多个应用；启停和重启影响整个进程。运行包用于安装或升级 vhttpd。') }
		'shortcuts' { ui_alert('快捷键说明', '⌘（macOS）/ Ctrl（Windows、Linux）\n\nN：新建运行环境    O：导入运行配置    ,：管理运行包\nX / C / V / A：剪切 / 复制 / 粘贴 / 全选\n\nTab / Shift+Tab：下一个 / 上一个控件\n⌘ / Ctrl+Return：提交当前表单\nEsc：返回或取消（主机指纹不会通过 Return 自动接受）') }
		'about' { app.about_open = true; app.environment_menu = ui.DropdownMenuState{}; ui.refresh() }
		'desktop_updates' {
			app.desktop_update_open = true
			app.environment_menu = ui.DropdownMenuState{}
			app.desktop_update_settings = ui.SettingsState{}
			app.start_desktop_update_check()
			ui.refresh()
		}
		'minimize', 'zoom', 'fullscreen' { menu_window_action(action) }
		else { handle_event(action) }
	}
	return true
}


// The fallback is for native backends which forward a command key to the host
// before consulting the menu. The declaration remains the single key map.
fn menu_key_command(items []ui.MenuItem, pressed ui.MenuShortcut) ?ui.MenuItem {
	for item in items {
		if item.separator { continue }
		if item.items.len > 0 {
			if found := menu_key_command(item.items, pressed) { return if item.enabled { found } else { ui.disabled(found) } }
		} else if item.shortcut != '' && ui.menu_shortcut_matches(ui.parse_menu_shortcut(item.shortcut), pressed) {
			return item
		}
	}
	return none
}

fn workbench_menu_key_command(menus []ui.Menu, key string) ?ui.MenuItem {
	pressed := ui.parse_menu_shortcut(if key == 'cmd+comma' || key == 'ctrl+comma' { key.replace('comma', ',') } else { key })
	if !ui.menu_shortcut_bindable(pressed) { return none }
	for menu in menus { if item := menu_key_command(menu.items, pressed) { return item } }
	return none
}

fn route_workbench_menu_key(key string) bool {
	app := unsafe { workshop }
	if item := workbench_menu_key_command(app.workbench_menus(build_window()), key) {
		// Disabled keys are consumed too: they must not leak into a text field.
		if item.enabled { handle_workbench_menu(item.id) }
		return true
	}
	return false
}
