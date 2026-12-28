module main

import app_meta
import egress
import app_variables
import ui

struct ProfileEditor {
mut:
	active      bool
	network     bool
	routes      RouteEditor
	health egress.HealthCheck
	environment bool
	deployment  string
	target      string
	server      string
	catalog     app_variables.Catalog
	alias       string
	selected    string
	kind        string
	id          string
	title       string
	rotating    bool
	editing     bool
	fields      map[string]string
}

fn (p ProfileEditor) change(action string) app_variables.Change {
	if action in ['profile_bind', 'profile_unbind'] {
		return app_variables.Change{ action: action, name: p.alias, value: p.selected, expected: p.catalog.bindings[p.alias] }
	}
	if action == 'profile_list' && !p.network { return app_variables.Change{ action: action } }
	mut values := map[string]string{}
	if action != 'profile_delete' {
		for k, v in p.fields { if v != '' { values[k] = v } }
	}
	if p.network {
		return app_variables.Change{
			action: 'profile_network_' + action.all_after('profile_')
			name: p.id
			value: if action == 'profile_save' { p.routes.encode() } else { '' }
			expected: p.catalog.network_revision
			health: p.health
			profile: app_variables.Profile{ kind: p.kind, name: p.title, values: values }
		}
	}
	mut change_template := app_meta.CredentialTemplate{}
	if p.deployment != '' {
		builtins := app_meta.Manifest{}.templates() or { map[string]app_meta.CredentialTemplate{} }
		if p.kind !in builtins { change_template = p.catalog.templates[p.kind] }
	}
	return app_variables.Change{ action: action, name: p.id, custom_template: change_template, profile: app_variables.Profile{ kind: p.kind, name: p.title, values: values } }
}

fn (mut p ProfileEditor) choose(alias string) {
	p.alias = alias
	p.kind = p.catalog.requirements[alias].kind
	p.selected = p.catalog.bindings[alias]
	if !p.catalog.profiles.any(it.id == p.selected && (alias == '' || it.kind == p.kind)) {
		for item in p.catalog.profiles {
			if alias == '' || item.kind == p.kind {
				p.selected = item.id
				break
			}
		}
	}
	p.fields.clear()
}

fn (mut p ProfileEditor) receive(catalog app_variables.Catalog, action string) {
	previous := p.alias
	selected := p.id
	p.catalog = catalog
	if p.network && action in ['profile_list', 'profile_save'] { p.routes = route_editor(catalog.network_rules);p.health=catalog.health }
	p.editing = false
	p.rotating = false
	p.id = ''
	p.title = ''
	mut aliases := catalog.requirements.keys()
	aliases.sort()
	p.choose(if previous in aliases {
		previous
	} else if p.environment {
		''
	} else if aliases.len > 0 {
		aliases[0]
	} else {
		''
	})
	if action in ['profile_create', 'profile_rotate'] && catalog.profiles.any(it.id == selected && (p.alias == '' || it.kind == p.kind)) {
		p.selected = selected
	}
}

fn profile_error(reason string) string {
	return match reason {
		'network_invalid_rules' { '请检查规则内容及顺序，MATCH 只能出现在最后。' }
		'network_invalid_server' { '请检查服务器地址、端口和 SNI。' }
		'network_invalid_login' { '用户名和密码需要一起填写或同时留空。' }
		'network_unknown_exit' { '请先创建规则中指定的网络出口。' }
		'network_changed' { '出口已被修改，请刷新后重试。' }
		'network_unsupported' { '请使用支持加密凭据和网络出口的运行包。' }
		'credential_already_exists' { '该凭据 ID 已存在。' }
		'credential_in_use' { '凭据正在使用，请先更换绑定。' }
		'credential_directory_not_private' { '请将凭据目录权限设为 0700。' }
		'credential_reference_missing', 'credential_reference_invalid' {
			'请检查引擎配置中的凭据引用。'
		}
		else { '凭据操作失败，请检查类型、必填字段与目录权限。' }
	}
}

fn (mut app Workshop) handle_profile_event(event string) bool {
	if !event.starts_with('profile_') { return false }
	if event == 'profile_environment' && app.workspace_page == .environment {
		app.variable_editor = ApplicationVariableEditor{ profiles: ProfileEditor{ active: true, environment: true } }
		app.workspace_page = .variables
		app.apply_application_variable('profile_list')
		return true
	}
	if (app.workspace_page != .variables && app.variable_editor.profiles.deployment == '') || app.variable_editor.sequence != 0 {
		return true
	}
	mut p := &app.variable_editor.profiles
	if event == 'profile_variables' && !app.variable_editor.inline_builtin() {
		p.network = false
		p.active = false
		app.variable_editor.message = ''
		return true
	}
	if event in ['profile_open','profile_network'] {
		app.variable_editor.profiles = ProfileEditor{ active:true, network:event == 'profile_network' }
		app.apply_application_variable('profile_list')
		return true
	}
	if !p.active { return true }
	app.variable_editor.message = ''
	if p.network && event=='profile_health_refresh' {app.apply_application_variable('profile_list');return true}
	if p.network && event.starts_with('profile_health_') {p.health_event(event);return true}
	if p.network && event.starts_with('profile_route_') {
		p.routes.event(event)
		return true
	}
	if p.network && event == 'profile_apply_routes' {
		if p.routes.invalid {return true}
		rules:=p.routes.validate() or {p.routes.result=err.msg();return true}
		p.health.validate(rules) or {p.routes.result='请检查探测地址、主备出口和对应规则。';return true}
		app.apply_application_variable('profile_save')
		return true
	}
	if event.starts_with('profile_field_') {
		p.fields[event.all_after('profile_field_')] = ui.text(event)
		return true
	}
	match event {
		'profile_cancel' {
			if p.deployment != '' {
				app.variable_editor = ApplicationVariableEditor{}
			} else {
				p.editing = false
				p.rotating = false
				p.id = ''
				p.title = ''
				p.fields.clear()
			}
		}
		'profile_back' {
			app.variable_editor = ApplicationVariableEditor{}
			app.workspace_page = .environment
		}
		'profile_refresh' { app.apply_application_variable('profile_list') }
		'profile_alias' {
			p.choose(ui.text(event))
		}
		'profile_select' { p.selected = ui.text(event).all_before(' · ') }
		'profile_type' {
			p.kind = ui.text(event)
			p.fields.clear()
		}
		'profile_id' { p.id = ui.text(event) }
		'profile_title' { p.title = ui.text(event) }
		'profile_new' {
			p.editing = true
			p.rotating = false
			p.fields.clear()
			p.id = if app.variable_editor.inline_builtin() && app_meta.valid_profile_id(p.catalog.bindings[p.alias]) && !p.catalog.profiles.any(it.id == p.catalog.bindings[p.alias]) {
				p.catalog.bindings[p.alias]
			} else {
				''
			}
			p.title = ''
			if p.alias == '' { p.kind = if p.network { if 'hy2' in p.catalog.templates { 'hy2' } else { 'http' } } else { 'aliyun' } }
		}
		'profile_edit', 'profile_remove' {
			for info in p.catalog.profiles {
				if info.id != p.selected { continue }
				p.id = info.id
				p.title = info.name
				p.kind = info.kind
				if event == 'profile_remove' {
					if ui_confirm_action('删除环境凭据', '确认删除这组凭据？已绑定的凭据需要先解绑。', '删除', true) {
						app.apply_application_variable('profile_delete')
					}
				} else {
					p.fields.clear()
					p.editing = true
					p.rotating = true
				}
				break
			}
		}
		'profile_save' {
			if !p.rotating || ui_confirm_action('轮换环境凭据', '所有引用该凭据的应用将使用新值。确认整组替换？', '轮换', true) {
				app.apply_application_variable(if p.rotating {
					'profile_rotate'
				} else {
					'profile_create'
				})
			}
		}
		'profile_bind', 'profile_unbind' { app.apply_application_variable(event) }
		else { return false }
	}
	return true
}

fn (editor ApplicationVariableEditor) inline_builtin() bool {
	return editor.application.builtin_entry != '' && editor.application.identity.app_id == ''
}

const profile_modal_id = 'credential_profile_modal'

fn variable_header(editor ApplicationVariableEditor, width f64) []ui.Element {
	p := editor.profiles
	app := if editor.application.label == '' {
		editor.application.id
	} else {
		editor.application.label
	}
	title := if p.environment {
		ui_text('环境凭据库')
	} else {
		app + ' · ' + ui_text('变量管理')
	}
	mut rows := [
		label('application_variables_title', title, 0, 166, width - 150, 21, workbench_colors.ink),
		back_button(if p.environment { 'profile_back' } else { 'application_variable_back' }, if p.environment {
			'返回环境'
		} else {
			'返回应用'
		}, width - 136, 162, 136, editor.sequence == 0),
	]
	if p.environment { return rows }
	if editor.inline_builtin() {
		rows << label('builtin_binding_title', '凭据绑定', 0, 214, width, 16, workbench_colors.ink)
		return rows
	}
	items := [
		ui.TabBarItem{ id: 'list', label: ui_text('应用变量'), action_id: 'profile_variables' },
		ui.TabBarItem{ id: 'binding', label: ui_text('凭据绑定'), action_id: 'profile_open' },
		ui.TabBarItem{ id: 'network', label: ui_text('网络出口'), action_id: 'profile_network' },
	]
	binding := p.active
	if tabs := workbench_tab_bar('variable_sections', title, items, if p.network {
		'network'
	} else if binding {
		'binding'
	} else {
		'list'
	},
		ui.rect(0, 208, if width < 480 { width } else { 480.0 }, ui.tab_bar_height(.segmented, .medium)), .segmented) {
		rows << tabs
	}
	return rows
}

fn profile_view(editor ApplicationVariableEditor, width f64) []ui.Element {
	p := editor.profiles
	ready := editor.sequence == 0
	mut rows := variable_header(editor, width)
	mut y := if p.environment { 216.0 } else { 260.0 }
	mut aliases := p.catalog.requirements.keys()
	aliases.sort()
	library := p.environment || p.network
	if p.network {
		y = p.route_view(mut rows, width, y, ready)
	}
	if !library && aliases.len > 1 {
		rows << label('profile_target_label', '选择应用需要的凭据', 0, y, width, 13, workbench_colors.muted)
		rows << form_select('profile_alias', p.alias, aliases, ui.rect(0, y + 26, width, 36), ready)
		y += 78
	}
	if !library && p.alias != '' {
		req := p.catalog.requirements[p.alias]
		rows << label('profile_requirement', p.alias + '  ·  ' + p.kind + '  ·  ' + ui_text(if req.required {
			'必填'
		} else {
			'可选'
		}), 0, y, width, 17, workbench_colors.ink)
		y += 30
		if req.description != '' {
			rows << label('profile_description', req.description, 0, y, width, 13, workbench_colors.muted)
			y += 28
		}
		bound := p.catalog.bindings[p.alias]
		available := p.catalog.profiles.any(it.id == bound && it.kind == p.kind)
		status := if bound == '' {
			ui_text('未绑定')
		} else if available {
			ui_text('已绑定') + ' · ' + bound
		} else {
			ui_text('凭据不可用') + ' · ' + bound
		}
		rows << label('profile_current', status, 0, y, width, 13, workbench_colors.ink)
		y += 40
	}
	mut choices := []string{}
	mut selected := ''
	for info in p.catalog.profiles {
		if !library && (p.alias == '' || info.kind != p.kind) { continue }
		item := info.id + ' · ' + info.kind + if info.name == '' { '' } else { ' · ' + info.name }
		choices << item
		if info.id == p.selected { selected = item }
	}
	if library {
		mut actions := []ui.Element{}
		if ready && p.catalog.templates.len > 0 {
			actions << scoped_action('profile_new', if p.network { '新建网络出口' } else { '新建凭据组' }, true, true)
		}
		if !p.editing {
			actions << scoped_action('profile_refresh', '刷新', false, ready)
		}
		if actions.len > 0 {
			toolbar, bottom := workspace_action_row(actions, width, 0, y)
			rows << toolbar
			y = bottom + 16
		}
	}
	if ready && p.catalog.templates.len > 0 {
		if !library && p.alias == '' {
			rows << label('profile_no_requirements', '当前应用配置没有声明凭据需求。', 0, y, width, 14, workbench_colors.muted)
			y += 40
		} else {
			if choices.len == 0 {
				hint := if library {
					ui_text('环境中还没有凭据。新建后可供应用使用。')
				} else {
					ui_text('没有可用的同类型凭据。新建后将自动绑定到') + ' ' + p.alias + '。'
				}
				rows << ui.label('profile_empty', hint, ui.rect(0, y, width, 44), ui.TextStyle{ size: 14, lines: 2, color: workbench_colors.muted })
				y += 54
			} else {
				rows << label('profile_choices', if library {
					'选择要管理的凭据组'
				} else {
					'选择环境中已有的凭据组'
				}, 0, y, width, 13, workbench_colors.muted)
				y += 28
				rows << form_select('profile_select', if selected == '' {
					ui_text('选择凭据组')
				} else {
					selected
				}, choices, ui.rect(0, y, width, 36), true)
				y += 52
			}
			if library {
				if selected != '' {
					users := p.catalog.usage[p.selected]
					rows << label('profile_usage', if users.len == 0 {
						ui_text('暂无应用使用')
					} else {
						ui_text('使用此凭据的应用') + ' · ' + users.len.str()
					}, 0, y, width, 13, workbench_colors.muted)
					y += 28
					for i, user in users {
						rows << label('profile_usage_' + i.str(), user, 0, y, width, 14, workbench_colors.ink)
						y += 26
					}
					y += 10
					group := action_group('profile_selection_actions', '所选凭据组', width, y, [
						scoped_action('profile_edit', '轮换…', false, true),
						scoped_action('profile_remove', '删除…', false, p.catalog.usage[p.selected].len == 0),
					])
					rows << group
					y += group.frame.height + 12
				}
			} else {
				bound := p.catalog.bindings[p.alias]
				mut actions := []ui.Element{}
				if choices.len > 0 {
					actions << scoped_action('profile_bind', if bound == '' { '绑定所选凭据' } else { '更换绑定' },
						true, selected != '' && p.selected != bound)
				}
				actions << scoped_action('profile_new', '新建并绑定…', choices.len == 0, true)
				if !editor.inline_builtin() && bound != '' {
					actions << scoped_action('profile_unbind', '解除绑定', false, true)
				}
				group := action_group('profile_binding_actions', '应用凭据绑定', width, y, actions)
				rows << group
				y += group.frame.height + 12
			}
		}
	}
	if !p.editing {
		if !library {
			rows << button('profile_refresh', '刷新', 0, y, 88, false, ready)
			y += 42
		}
		if !ready || editor.message != '' {
			rows << ui.label('profile_feedback', ui_text(if ready {
				editor.message
			} else {
				'正在处理凭据…'
			}), ui.rect(0, y, width, 50), ui.TextStyle{ size: 13, lines: 2, color: workbench_colors.muted })
		}
	}
	return rows
}

fn profile_dialog(editor ApplicationVariableEditor, bounds ui.Rect) !ui.Element {
	p := editor.profiles
	ready := editor.sequence == 0
	width := connection_dialog_width(bounds) - 48
	binding := p.alias != '' && p.deployment == '' && !p.rotating
	title := if p.network { if p.rotating { '轮换网络出口' } else { '新建网络出口' } } else if p.rotating {
		'轮换凭据组'
	} else if binding {
		'新建并绑定凭据'
	} else {
		'新建凭据组'
	}
	mut form := []ui.Element{}
	mut y := 4.0
	if p.alias != '' {
		form << label('profile_dialog_target', ui_text(if p.deployment != '' {
			'部署时使用'
		} else {
			'绑定到'
		}) + ' · ' + p.alias + '  /  ' + p.kind, 0, y, width, 14, workbench_colors.ink)
		y += 36
	} else {
		mut kinds := p.catalog.templates.keys()
		kinds.sort()
		form << label('profile_kind_label', '凭据类型', 0, y, width, 13, workbench_colors.muted)
		form << form_select('profile_type', p.kind, kinds, ui.rect(0, y + 25, width, 36), ready && !p.rotating)
		y += 72
	}
	form << label('profile_id_label', '凭据 ID *', 0, y, width, 13, workbench_colors.muted)
	form << input('profile_id', p.id, '小写字母或数字开头，可包含 - 和 _', 0, y + 25, width, ready && !p.rotating)
	y += 72
	form << label('profile_title_label', '显示名称（可选）', 0, y, width, 13, workbench_colors.muted)
	form << input('profile_title', p.title, '', 0, y + 25, width, ready)
	y += 72
	template := p.catalog.templates[p.kind]
	mut keys := template.fields.keys()
	keys.sort()
	mut complete := app_meta.valid_profile_id(p.id) && keys.len > 0
	for key in keys {
		field := template.fields[key]
		if field.required && p.fields[key].trim_space() == '' { complete = false }
		caption := if field.label == '' { key } else { field.label }
		form << label('profile_label_' + key, caption + if field.required { ' *' } else { '' }, 0, y, width, 13, workbench_colors.muted)
		form << ui.Element{ ...input('profile_field_' + key, p.fields[key], '', 0, y + 25, width, ready), secure: field.secret }
		y += 72
	}
	if editor.message != '' || !ready {
		form << ui.label('profile_dialog_feedback', ui_text(if ready {
			editor.message
		} else {
			'正在处理凭据…'
		}), ui.rect(0, y, width, 42), ui.TextStyle{ size: 13, lines: 2, color: workbench_colors.ink })
		y += 46
	}
	form << button('profile_save', if p.rotating {
		'整组替换'
	} else if binding {
		'新建并绑定'
	} else if p.deployment != '' {
		'新建并选用'
	} else {
		'保存凭据组'
	}, width - 174, y + 6, 174, true, ready && complete)
	return connection_dialog(profile_modal_id, 'profile_cancel', title, bounds, form)
}
