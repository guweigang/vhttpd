module main

import app_variables
import host
import math
import ui

struct ApplicationVariableEditor {
mut:
	application            host.RuntimeApplication
	profiles               ProfileEditor
	entries                []app_variables.Entry
	can_import_credentials bool
	pending_action         string
	sequence               u64
	copy_result            chan host.ApplicationVariableCopyResult = chan host.ApplicationVariableCopyResult{cap: 1}
	name                   string
	value                  string
	secret                 bool
	message                string
}

fn (mut app Workshop) open_application_variables(id string) {
	for application in app.workspace_data().applications {
		if application.id != id || !can_manage_application_variables(application) { continue }
		app.variable_editor = ApplicationVariableEditor{ application: application }
		app.workspace_page = .variables
		if application.builtin_entry != '' && application.identity.app_id == '' {
			app.variable_editor.profiles.active = true
			app.apply_application_variable('profile_list')
		} else {
			app.apply_application_variable('list')
		}
		return
	}
}

fn can_manage_application_variables(application host.RuntimeApplication) bool {
	return (application.builtin_entry != '' || application.identity.app_id != '') && application.identity_error == ''
		&& application.engines.any(it.kind == 'vjsx')
}

fn (mut app Workshop) apply_application_variable(action string) {
	deploying := app.variable_editor.profiles.deployment != ''
	if (app.workspace_page != .variables && !deploying) || app.variable_editor.sequence > 0 {
		return
	}
	if deploying && (!app.show_component_install || app.component_target != app.variable_editor.profiles.target
		|| app.active_component_preview().id != app.variable_editor.profiles.deployment || action != 'profile_create') {
		return
	}
	editor := app.variable_editor
	engines := editor.application.engines.filter(it.kind == 'vjsx')
	if engines.len == 0 && !editor.profiles.environment { return }
	engine_id := if editor.profiles.environment { '@environment' } else { engines[0].id }
	if action in ['set', 'delete'] && !app_variables.valid_name(editor.name) {
		app.variable_editor.message = '请输入有效的变量名。'
		return
	}
	if action == 'copy' && !editor.entries.any(it.name == editor.name && it.configured) { return }
	changing_to_plain := action == 'set' && !editor.secret
		&& editor.entries.any(it.name == editor.name && it.secret && it.configured)
	change_action := if changing_to_plain { 'set_with_secret' } else { action }
	request := host.ApplicationVariableRequest{
		include_import_status: true
		builtin_entry: if editor.application.identity.app_id == '' {editor.application.builtin_entry} else {''}
		app_id:                editor.application.identity.app_id
		installation_id:       editor.application.identity.installation_id
		change: if action.starts_with('profile_') {
			editor.profiles.change(action)
		} else {
			app_variables.Change{
				action: change_action
				name: editor.name
				value: if action == 'set' { editor.value } else { '' }
				secret: editor.secret
				keep_value: changing_to_plain && editor.value == ''
			}
		}
	}
	if deploying && !app.component_remote() {
		view := host.edit_application_variables(app.component_target, engine_id, request) or {
			app.variable_editor.message = profile_error(err.msg())
			return
		}
		app.apply_application_variable_view(view, action)
		return
	}
	if !deploying && app.environment_id == '' {
		if app.selected < 0 || app.selected >= app.projects.len { return }
		if action == 'copy' {
			value := app_variables.copy_for_engine(app.projects[app.selected].config_path,
				engine_id, request) or {
				app.variable_editor.message = '无法读取已保存的变量值，请刷新后重试。'
				return
			}
			app.copy_application_variable_to_clipboard(value)
			return
		}
		view := host.edit_application_variables(app.projects[app.selected].config_path, engine_id, request) or {
			app.variable_editor.message = if action.starts_with('profile_') {
				profile_error(err.msg())
			} else {
				'本地变量操作失败，请检查应用安装和运行目录权限。'
			}
			return
		}
		app.apply_application_variable_view(view, action)
		return
	}
	if !app.server_snapshot.connected || app.server_snapshot.server_id != (if deploying {
		editor.profiles.server
	} else {
		app.environment_id
	}) {
		app.variable_editor.message = '请先在连接与服务器页连接当前服务器。'
		return
	}
	next := app.server_sequence + 1
	select {
		app.server_worker.commands <- host.ServerCommand{
			action:                .application_variables
			sequence:              next
			name:                  engine_id
			server:                app.server_snapshot.server
			project_id:            if deploying {editor.profiles.target} else {app.remote_id}
			application_variables: request
			application_variable_copy_reply: editor.copy_result
		} {
			app.server_sequence = next
			app.variable_editor.sequence = next
			app.variable_editor.pending_action = action
			app.variable_editor.message = ''
		}
		else {
			app.variable_editor.message = '操作队列繁忙，请稍候。'
		}
	}
}

fn (mut app Workshop) copy_application_variable_to_clipboard(value string) {
	app.variable_editor.message = if ui.set_clipboard_text(value) {
		'已复制到剪贴板。'
	} else {
		'无法写入系统剪贴板。'
	}
}

fn (mut app Workshop) poll_application_variable_copy() {
	if app.workspace_page != .variables || app.variable_editor.pending_action != 'copy' { return }
	select {
		reply := <-app.variable_editor.copy_result {
			app.variable_editor.sequence = 0
			app.variable_editor.pending_action = ''
			if reply.error != '' {
				app.variable_editor.message = reply.error
			} else {
				app.copy_application_variable_to_clipboard(reply.value)
			}
		}
		else {}
	}
}

fn (mut app Workshop) receive_application_variables(result host.ApplicationVariableResult) {
	if result.sequence == 0 || app.variable_editor.sequence != result.sequence
		|| app.variable_editor.pending_action == 'copy' { return }
	app.variable_editor.sequence = 0
	app.variable_editor.message = result.error
	action := app.variable_editor.pending_action
	app.variable_editor.pending_action = ''
	if result.error == '' {
		app.apply_application_variable_view(result.view, action)
	}
}

fn (mut app Workshop) apply_application_variable_view(view app_variables.View, action string) {
	if action.starts_with('profile_') {
		p := app.variable_editor.profiles
		if p.deployment != '' {
			if app.show_component_install && app.active_component_preview().id == p.deployment && app.component_target == p.target && view.catalog.profiles.any(it.id == p.id && it.kind == p.kind) {
				app.component_variable_values['credentials.' + p.alias] = p.id
			}
			app.variable_editor = ApplicationVariableEditor{}
			return
		}
		create_binding := action == 'profile_create' && p.alias != ''
		alias := p.alias
		created := p.id
		expected := p.catalog.bindings[alias]
		app.variable_editor.profiles.receive(view.catalog, action)
		if create_binding {
			current := app.variable_editor.profiles
			if current.alias != alias || current.selected != created || current.catalog.bindings[alias] != expected {
				app.variable_editor.message = '凭据已创建，绑定目标有变化，请重新选择。'
			} else if expected == created {
				app.variable_editor.message = '凭据已创建，当前引用已可用。'
			} else {
				app.apply_application_variable('profile_bind')
			}
			return
		}
		app.variable_editor.message = if action == 'profile_list' {
			''
		} else if p.network {
			'网络配置已保存，支持热更新的运行包会自动应用。'
		} else if action == 'profile_bind' && app.variable_editor.application.builtin_entry != '' && app.variable_editor.application.identity.app_id == '' {
			'已保存引用，重启运行环境后生效。'
		} else {
			'凭据配置已保存。'
		}
		return
	}
	app.variable_editor.entries = view.entries
	app.variable_editor.can_import_credentials = view.can_import_credentials
	if action == 'set' {
		for entry in view.entries {
			if entry.name != app.variable_editor.name { continue }
			app.variable_editor.secret = entry.secret
			app.variable_editor.value = if entry.secret { '' } else { entry.value }
			break
		}
	} else if action == 'delete' {
		app.variable_editor.value = ''
	}
	app.variable_editor.message = match action {
		'list' { '' }
		'import_scoped_credentials' { '变量已导入。' }
		else { '变量已保存。' }
	}
}

fn (mut app Workshop) handle_application_variable_event(event string) bool {
	if app.handle_profile_event(event) { return true }
	if event.starts_with('workspace_app_variables_') {
		app.open_application_variables(event.all_after('workspace_app_variables_'))
		return true
	}
	if app.workspace_page != .variables { return false }
	if event.starts_with('application_variable_pick_') {
		name := event.all_after('application_variable_pick_')
		for entry in app.variable_editor.entries {
			if entry.name != name { continue }
			app.variable_editor.name = name
			app.variable_editor.value = if entry.secret { '' } else { entry.value }
			app.variable_editor.secret = entry.secret
			app.variable_editor.message = ''
			break
		}
		return true
	}
	match event {
		'application_variable_name' { app.variable_editor.name = ui.text(event) }
		'application_variable_value' { app.variable_editor.value = ui.text(event) }
		'application_variable_secret' {
			if !app.variable_editor.entries.any(it.name == app.variable_editor.name && it.secret_required) {
				app.variable_editor.secret = !app.variable_editor.secret
			}
		}
		'application_variable_refresh' { app.apply_application_variable('list') }
		'application_variable_import' {
			if app.variable_editor.can_import_credentials && app.variable_editor.sequence == 0
				&& ui_confirm_action('导入应用变量', '将在当前应用的目录中读取 .runtime/credentials.json。已有变量值会保留，导入项按密钥处理。', '导入', false) {
				app.apply_application_variable('import_scoped_credentials')
			}
		}
		'application_variable_save' { app.apply_application_variable('set') }
		'application_variable_delete' { app.apply_application_variable('delete') }
		'application_variable_copy' { app.apply_application_variable('copy') }
		'application_variable_back' {
			app.variable_editor = ApplicationVariableEditor{}
			app.workspace_page = .applications
		}
		else { return false }
	}
	return true
}

const application_variables_list_id = 'application_variables_list'

fn (editor &ApplicationVariableEditor) value_placeholder(focused bool) string {
	if focused || editor.value != '' { return '' }
	for entry in editor.entries {
		if entry.name != editor.name || !entry.configured { continue }
		if entry.secret {
			return if editor.secret { '密钥已设置（值已隐藏）' } else { '留空以保留原值' }
		}
		return '空值'
	}
	return '变量值'
}

fn application_variables_view(app &Workshop, width f64) []ui.Element {
	editor := app.variable_editor
	if editor.profiles.active { return profile_view(editor, width) }
	ready := editor.sequence == 0
	name := editor.name
	configured := editor.entries.any(it.name == name && it.configured)
	secret_required := editor.entries.any(it.name == name && it.secret_required)
	mut rows := variable_header(editor, width)
	rows << ui.label('application_variables_subtitle', ui_text('变量只作用于当前应用。密钥不会回显，可复制已保存的值。'),
		ui.rect(0, 252, width, 38), ui.TextStyle{size: 12, color: workbench_colors.muted, lines: 2})
	columns := width >= 680
	list_width := if columns { 280.0 } else { width }
	list_y := 296.0
	list_title := ui_text('变量列表') + ' · ' + editor.entries.len.str()
	mut selector := [
		label('application_variables_list_title', list_title, 10, 14, list_width - 104, 12, workbench_colors.muted),
		button('application_variable_refresh', '刷新', list_width - 92, 6, 82, false, ready),
	]
	mut items := []ui.ListItem{cap: editor.entries.len}
	for entry in editor.entries {
		items << ui.ListItem{
			id: 'application_variable_pick_' + entry.name
			title: entry.name
			description: if !entry.configured {
				ui_text(if entry.required { '必填 · 未设置' } else { '未设置' })
			} else if entry.secret {
				ui_text('密钥 · 已设置')
			} else {
				ui_text('普通变量 · 已设置')
			}
			enabled: ready
		}
	}
	mut list_bottom := 46.0
	if items.len > 0 {
		maximum := if columns { 352.0 } else { 308.0 }
		content_height := workbench_item_list_content_height(items)
		list_height := math.min(content_height, maximum)
		if content_height > maximum {
			selector << label('application_variables_scroll_hint', '在列表内滚动查看更多', 10, list_bottom, list_width - 20, 12, workbench_colors.muted)
			list_bottom += 30
		}
		if variables := workbench_item_list(application_variables_list_id, ui_text('应用变量'),
			ui.rect(6, list_bottom, list_width - 12, list_height), items, 'application_variable_pick_' + name) {
			selector << variables
			list_bottom += list_height
		}
	} else if ready {
		selector << label('application_variables_empty', '暂无变量', 10, list_bottom, list_width - 20, 12, workbench_colors.muted)
		list_bottom += 25
	}
	if editor.can_import_credentials {
		selector << button('application_variable_import', '从 credentials.json 导入…', 10, list_bottom + 12, list_width - 20, false, ready)
		list_bottom += 46
	}
	selector_height := list_bottom + 10
	rows << ui.view('application_variable_selector', ui.rect(0, list_y, list_width, selector_height),
		ui.BoxStyle{bg: workbench_colors.sidebar, radius: 8}, selector)
	x := if columns { list_width + 24 } else { 0.0 }
	y := if columns { list_y } else { list_y + selector_height + 22 }
	form_width := width - x
	rows << label('application_variable_editor_title', '编辑或新建变量', x, y + 2, form_width, 15, workbench_colors.ink)
	rows << label('application_variable_name_label', '变量名', x, y + 38, form_width, 12, workbench_colors.muted)
	rows << input('application_variable_name', name, '例如 API_TOKEN', x, y + 62, form_width, ready)
	rows << label('application_variable_value_label', '变量值', x, y + 109, form_width, 12, workbench_colors.muted)
	value_id := 'application_variable_value'
	value_hint := editor.value_placeholder(ui.focused_id() == value_id)
	rows << ui.Element{
		...input(value_id, editor.value, value_hint,
			x, y + 133, form_width - 124, ready)
		secure: editor.secret
		accessibility_label: '变量值'
	}
	rows << button('application_variable_copy', '复制已保存值', x + form_width - 112, y + 133, 112, false, ready && configured)
	rows << ui.Element{
		...ui.checkbox('application_variable_secret', ui_text(if secret_required { '应用声明为密钥' } else { '设为密钥' }),
			editor.secret || secret_required,
			ui.rect(x, y + 178, form_width, 34), ui.TextStyle{size: 13, color: workbench_colors.ink})
		enabled: ready && !secret_required
	}
	rows << button('application_variable_delete', '删除变量', x, y + 226, 112, false, ready && configured)
	rows << button('application_variable_save', '保存变量', x + form_width - 112, y + 226, 112, true,
		ready && app_variables.valid_name(name))
	status := if ready {
		editor.message
	} else if editor.pending_action == 'copy' {
		'正在复制已保存的变量值…'
	} else {
		'正在读取远端变量…'
	}
	if status != '' {
		rows << ui.label('application_variable_status', ui_text(status), ui.rect(x, y + 272, form_width, 48),
			ui.TextStyle{size: 12, color: workbench_colors.muted, lines: 3})
	}
	return rows
}
