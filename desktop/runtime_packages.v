module main

import host
import ui

fn (app &Workshop) managed_runtime_projects() []host.RemoteProfile {
	return app.server_snapshot.projects.filter(it.runtime_id != '' && it.config_path == app.server_snapshot.root + '/instances/' + it.name + '/vhttpd.toml')
}

fn (app &Workshop) selected_upgrade_project() string {
	projects := app.managed_runtime_projects()
	if projects.any(it.id == app.server_upgrade_project) { return app.server_upgrade_project }
	if projects.any(it.id == app.remote_snapshot.profile_id) {
		return app.remote_snapshot.profile_id
	}
	if projects.any(it.id == app.remote_id) { return app.remote_id }
	if projects.len == 1 { return projects[0].id }
	return ''
}

fn (app &Workshop) runtime_label(id string) string {
	for runtime in app.server_snapshot.runtimes { if runtime.id == id { return runtime.label() } }
	return if id == '' { '尚未绑定运行包' } else { '版本信息待刷新' }
}

fn runtime_remote_view(app &Workshop, width f64) []ui.Element {
	state := app.server_snapshot
	active := state.server_id == app.runtime_server_id && state.connected && app.remote_servers.any(it.id == app.runtime_server_id && it == state.server)
	busy := app.server_busy || state.busy || state.upgrades.any(!it.finished()) || app.deployment_running()
	mut rows := [label('server_runtime_title', '远端运行包', 0, 12, width, 22, workbench_colors.ink)]
	if !active {
		rows << state_notice('server_need_connect', '先连接目标服务器', '连接后可查看此主机安装的版本，以及各运行环境正在使用的版本。', ui.rect(0, 58, width, 104), 'info')
		rows << button('server_go_connect', '连接此服务器', 0, 180, 160, true, !busy)
		return rows
	}
	rows << ui.label('runtime_relationship', '安装到主机的版本库；已有运行环境保持当前版本。',
		ui.rect(0, 48, width, 38), ui.TextStyle{size: 12, color: workbench_colors.muted, lines: 2})
	install_actions := action_group('runtime_install_actions', '安装运行包到主机', width, 94, [
		button('server_install', '下载运行包…', 0, 0, 136, state.runtimes.len == 0, !busy),
		button('server_package', '从本地安装…', 0, 0, 142, false, !busy),
	])
	rows << install_actions
	mut y := install_actions.frame.y + install_actions.frame.height + 20
	projects := app.managed_runtime_projects()
	selected := projects.filter(it.id == app.selected_upgrade_project())
	creating := app.runtime_create_open
	rows << label('runtime_environment_label', if creating { '1. 新建运行环境' } else { '1. 选择运行环境' },
		0, y, width, 15, workbench_colors.ink)
	y += 30
	create_action_width := 174.0
	inline_action := width >= 340
	field_width := if inline_action { width - create_action_width - 12 } else { width }
	if creating {
		rows << input('server_instance_name', app.server_instance_name, '运行环境名称', 0, y,
			field_width, !busy)
	} else {
		name := if selected.len == 1 {
			selected[0].name
		} else if projects.len == 0 {
			ui_text('暂无已绑定的运行环境')
		} else {
			ui_text('请选择运行环境')
		}
		mut choices := projects.map(it.name)
		if name !in choices { choices.prepend(name) }
		rows << form_select('server_upgrade_environment', name, choices,
			ui.rect(0, y, field_width, 36), !busy && projects.len > 0)
	}
	if !inline_action { y += 44 }
	rows << button(if creating { 'runtime_create_back' } else { 'runtime_create_open' },
		if creating { '取消新建' } else { '新建运行环境…' },
		if inline_action { field_width + 12 } else { 0.0 }, y, create_action_width, false, !busy)
	y += 48
	hint := if creating {
		ui_text('输入环境名称，然后选择运行包。')
	} else if selected.len == 1 {
		ui_text('当前运行包：') + app.runtime_label(selected[0].runtime_id)
	} else {
		ui_text('可选择已有环境切换版本，也可新建运行环境。')
	}
	rows << ui.label('runtime_current_binding', hint, ui.rect(0, y, width, 38),
		ui.TextStyle{size: 12, color: workbench_colors.muted, lines: 2})
	y += 50
	runtime_id := if creating { app.selected_create_runtime() } else { app.selected_server_runtime() }
	removable := state.runtimes.any(it.id == runtime_id && it.id != 'legacy')
		&& !state.projects.any(it.runtime_id == runtime_id)
	remove_action := button('remove_remote_runtime_' + runtime_id, '移除所选运行包…', 0, 0,
		148, false, removable && !busy && !app.removal_busy())
	remove_width := workspace_action_width(remove_action)
	show_remove := !creating && state.runtimes.len > 0
	inline_remove := width >= 198 + 84 + remove_width
	heading_width := width - 84 - if show_remove && inline_remove { remove_width + 12 } else { 0.0 }
	rows << label('server_runtime_list_heading', '2. 选择已安装运行包', 0, y, heading_width, 15, workbench_colors.ink)
	if show_remove && inline_remove {
		rows << workbench_action_frame(remove_action, ui.rect(width - 84 - remove_width, y - 6, remove_width, 34))
	}
	rows << button('server_refresh', '刷新', width - 72, y - 6, 72, false, !busy)
	y += 34
	mut packages := []ui.ListItem{}
	current_id := if selected.len == 1 {
		selected[0].runtime_id
	} else {
		''
	}
	mut runtimes := state.runtimes.filter(it.id == current_id)
	runtimes << state.runtimes.filter(it.id != current_id)
	for runtime in runtimes {
		current := !creating && current_id == runtime.id
		users := state.projects.filter(it.runtime_id == runtime.id).map(it.name)
		meta := if current {
			ui_text('此环境正在使用')
		} else if users.len > 0 {
			ui_text('使用环境：') + users.join(', ')
		} else {
			ui_text('尚无运行环境使用')
		}
		packages << ui.ListItem{
			id: 'server_runtime_choice_' + runtime.id
			title: runtime.label()
			description: meta
			enabled: !busy
		}
	}
	if packages.len == 0 {
		rows << label('runtime_empty_library', '尚未安装运行包，请先下载或从本地安装。', 12, y + 14, width - 24, 12, workbench_colors.muted)
		y += 68
	} else {
		height := workbench_item_list_height(packages, 228)
		if list := workbench_item_list('workbench_list_installed_packages', ui_text('运行包'),
			ui.rect(0, y, width, height), packages, 'server_runtime_choice_' + runtime_id) {
			rows << list
			y += height + 20
		}
	}
	if show_remove && !inline_remove {
		rows << workbench_action_frame(remove_action, ui.rect(width - remove_width, y - 8, remove_width, 34))
		y += 42
	}

	if creating {
		rows << runtime_create_form(app, width, y)
		y = elements_height(rows)
	} else if selected.len == 1 {
		target := app.selected_server_runtime()
		if target == selected[0].runtime_id {
			rows << ui.label('runtime_already_current', '当前环境已使用所选版本。点击列表中的其他版本，查看切换预览。', ui.rect(0, y, width, 48), ui.TextStyle{ size: 12, color: workbench_colors.muted, lines: 2 })
			y += 62
		} else if target != '' {
			preview_lines := if width >= 460 { 4 } else { 6 }
			preview_height := f64(preview_lines * 18)
			rows << ui.label('runtime_switch_preview', '切换预览 · ' + selected[0].name + '\n当前：' + app.runtime_label(selected[0].runtime_id) + '\n目标：' + app.runtime_label(target) + '\n确认后，该环境内全部应用将短暂停机并重启。', ui.rect(0, y, width, preview_height), ui.TextStyle{ size: 12, color: workbench_colors.ink, lines: preview_lines })
			y += preview_height + 8
			rows << button('server_upgrade', '切换运行包…', width - 146, y, 146, true, app.can_upgrade_selected_project())
			y += 54
		}
		for upgrade in state.upgrades {
			own := app.runtime_operation_sequence > 0 && app.runtime_operation_server == state.server_id && state.runtime_result.sequence == app.runtime_operation_sequence && state.runtime_result.action == 'upgrade' && state.runtime_result.target == selected[0].id && upgrade.id !in app.runtime_upgrade_before
			if upgrade.config_path != selected[0].config_path || (upgrade.finished() && !own) {
				continue
			}
			rows << state_notice('runtime_active_upgrade', if upgrade.phase == 'completed' {
				'本次切换已完成 · ' + selected[0].name
			} else {
				host.upgrade_phase_title(upgrade)
			}, if upgrade.error != '' {
				host.upgrade_error_hint(upgrade)
			} else if upgrade.phase == 'completed' {
				'此运行环境已使用 ' + app.runtime_label(upgrade.target_id) + '。'
			} else {
				'正在处理 ' + selected[0].name + ' 的版本切换。'
			}, ui.rect(0, y, width, 104), if upgrade.phase == 'completed' {
				'good'
			} else if upgrade.finished() {
				'warning'
			} else {
				'info'
			})
			y += 120
		}
		history := state.upgrades.filter(it.finished() && it.config_path == selected[0].config_path)
		if history.len > 0 {
			mut records := []ui.Element{}
			mut record_y := 10.0
			if app.runtime_history_open {
				for upgrade in history {
					result := if upgrade.phase == 'completed' {
						'该次切换已完成'
					} else if upgrade.phase == 'rolled_back' {
						'该次切换失败，已恢复原版本'
					} else {
						'该次切换未完成'
					}
					records << ui.label('upgrade_status_' + upgrade.id, '历史记录 · ' + selected[0].name + ' · ' + ui_text(result) + '\n' + app.runtime_label(upgrade.previous_id) + ' → ' + app.runtime_label(upgrade.target_id), ui.rect(0, record_y, width, 72), ui.TextStyle{ size: 12, color: workbench_colors.muted, lines: 3 })
					record_y += 82
					records << ui.label('upgrade_log_' + upgrade.id, '该次操作日志：' + upgrade.config_path.all_before_last('/') + '/.desktop-upgrades/' + upgrade.id + '/runtime.log', ui.rect(0, record_y, width, 56), ui.TextStyle{ size: 11, color: workbench_colors.muted, lines: 3 })
					record_y += 68
				}
			}
			height := ui.component_metrics(.medium).height + if app.runtime_history_open { record_y } else { 0.0 }
			if disclosure := ui.collapsible(ui.CollapsibleConfig{
				id: 'runtime_history'
				frame: ui.rect(0, y, width, height)
				title: ui_text('历史切换记录（${history.len}）')
				open: app.runtime_history_open
				action_id: 'runtime_history_toggle'
				children: records
				theme: workbench_component_theme
			}) {
				rows << disclosure
				y += height + 16
			}
		}
	}
	result := state.runtime_result
	if app.runtime_form_error != '' {
		rows << state_notice('runtime_operation_error', '无法继续', app.runtime_form_error, ui.rect(0, y, width, 96), 'warning')
		y += 112
	} else if app.runtime_operation_sequence > 0 && app.runtime_operation_server == state.server_id && result.sequence == app.runtime_operation_sequence && (result.error || result.action != 'upgrade') {
		rows << state_notice('runtime_operation_result', if result.error {
			'本次操作未完成'
		} else if result.action == 'install' {
			'运行包安装完成'
		} else {
			'运行环境创建完成'
		}, result.message, ui.rect(0, y, width, 104), if result.error { 'warning' } else { 'info' })
		y += 120
	} else if busy {
		installing := app.server_busy && app.runtime_operation_sequence == app.server_sequence
			&& app.runtime_operation_server == state.server_id && app.runtime_operation_install
		if installing {
			text := if app.runtime_selected_tag != '' {
				'正在下载并校验远端运行包…'
			} else {
				'正在准备并校验远端运行包…'
			}
			if spinner := workbench_loading('runtime_remote_loading', text,
				ui.rect(0, y + 4, 20, 20), workbench_colors.paper) {
				rows << spinner
			}
			rows << label('runtime_operation_busy', text, 28, y, width - 28, 12, workbench_colors.muted)
		} else {
			rows << label('runtime_operation_busy', '正在处理当前请求，请稍候…', 0, y, width, 12, workbench_colors.muted)
		}
		y += 40
	}
	return rows
}

fn runtime_create_form(app &Workshop, width f64, top f64) []ui.Element {
	mut rows := []ui.Element{}
	mut y := top
	state := app.server_snapshot
	editable := !app.server_busy && !state.busy && !state.upgrades.any(!it.finished()) && !app.deployment_running()
	rows << label('server_create_heading', '3. 配置新运行环境', 0, y, width, 15, workbench_colors.ink)
	y += 38
	if templates := workbench_radio_group(ui.RadioGroupConfig{
		id: 'server_template_choices'
		frame: ui.rect(4, y, width - 8, 84)
		options: [
			ui.RadioOption{value: '2', label: ui_text('仅基础环境（推荐）')},
			ui.RadioOption{value: '0', label: ui_text('HTTP 入门')},
			ui.RadioOption{value: '1', label: 'JSON API'},
		]
		selected: app.server_template.str()
		enabled: editable
		accessibility_label: ui_text('选择初始化方式')
	}, ['server_template_environment', 'server_template_http', 'server_template_api']) {
		rows << templates
	}
	y += 97
	rows << label('server_ports_label', '业务监听端口 / Admin 端口（均通过 SSH 访问）', 0, y, width, 12, workbench_colors.muted)
	rows << input('server_web_port', app.server_web_port, '业务端口', 0, y + 24, 150, editable && app.server_template != 2)
	rows << input('server_admin_port', app.server_admin_port, 'Admin 端口', 166, y + 24, 150, editable)
	y += 79
	rows << label('server_instance_path', state.root + '/instances/' + app.server_instance_name, 0, y, width, 11, workbench_colors.muted)
	rows << button('server_create', '创建、启动并打开 Admin UI', 0, y + 30, 260, true, editable && app.selected_create_runtime() != '')
	return rows
}
