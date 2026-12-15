module main

import host
import ui

fn (mut app Workshop) handle_takeover_event(event string) bool {
	if !event.starts_with('takeover_') { return false }
 if app.takeover_auto_sequence > 0 { return true }
	match event {
		'takeover_runtime_start' {
			if app.takeover_current_application() != none && app.environment_id == '' && app.local_command_enabled('start') {
				app.launch()
			}
		}
		'takeover_open', 'takeover_database_open' {
			if app.environment_id != '' || app.selected < 0 || app.selected >= app.projects.len {
				return true
			}
			data := app.workspace_data()
			selected := app.selected_workspace_application(data)
			applications := data.applications.filter(it.id == selected && it.engines.any(it.kind == 'vjsx'))
			if applications.len != 1 {
				app.notice = '请先选择一个 vjsx 应用，再打开本地接管。'
				return true
			}
			application := applications[0]
			path := app.projects[app.selected].config_path
			changed := app.takeover_application_id != application.id || app.takeover_application_uuid != application.identity.app_id || app.takeover_config_path != path
			if changed && (app.snapshot.takeover_status.local_in_flight > 0 || (app.snapshot.takeover_status.active && (app.snapshot.takeover_status.application_id != application.identity.app_id || app.snapshot.takeover_status.application_id == app.takeover_application_uuid))) {
				app.notice = '已有应用正在接管或收尾，请先结束当前接管，再切换应用。'
				app.show_takeover = true
				return true
			}
			if changed {
				app.takeover_database_id = ''
				app.takeover_binding_id = ''
				app.takeover_account = ''
				app.takeover_relay = if app.snapshot.takeover_status.active {
					app.snapshot.takeover_relay_id
				} else {
					host.project_takeover_relay(path)
				}
			}
			app.takeover_application_id = application.id
			app.takeover_application_uuid = application.identity.app_id
			app.takeover_config_path = path
			targets := app.takeover_targets()
			if targets.len == 1 {
				app.takeover_binding_id = targets[0].key()
			} else if app.snapshot.database_relay_installation != '' {
				owned_targets := targets.filter(it.binding.installation_id == app.snapshot.database_relay_installation)
				if owned_targets.len == 1 { app.takeover_binding_id = owned_targets[0].key() }
			} else if app.snapshot.takeover_status.active {
				owned_targets := targets.filter(it.binding.installation_id == app.snapshot.takeover_status.installation_id && it.binding.app_id == app.snapshot.takeover_status.application_id)
				if owned_targets.len == 1 { app.takeover_binding_id = owned_targets[0].key() }
			}
			if takeover_matches_target(app.snapshot.takeover_status, app.selected_takeover_target()) {
				app.takeover_account = if app.snapshot.takeover_status.accounts.len == 1 {
					app.snapshot.takeover_status.accounts[0]
				} else {
					''
				}
			}
			app.show_takeover = true
			app.show_database_relay = event == 'takeover_database_open'
			if app.show_database_relay { app.load_takeover_database_choices() }
			app.notice = ''
		}
		'takeover_close' {
			app.show_takeover = false
			app.show_database_relay = false
			app.show_relay_monitor = false
		}
		'takeover_monitor', 'takeover_monitor_all' { app.show_relay_monitor = true }
		'takeover_monitor_back' { app.show_relay_monitor = false }
		'takeover_relay' {
			if !app.snapshot.takeover_status.active && app.snapshot.takeover_status.local_in_flight == 0 {
				app.takeover_relay = ui.text(event)
			}
		}
		'takeover_account' { app.takeover_account = ui.text(event) }
		'takeover_database_resource' { app.takeover_database_id = ui.text(event) }
		'takeover_binding' {
			if app.snapshot.takeover_status.active || app.snapshot.takeover_status.local_in_flight > 0 {
				return true
			}
			app.takeover_binding_id = ''
			for target in app.takeover_targets() {
				if target.label == ui.text(event) {
					if app.takeover_binding_id != target.key() {
						app.takeover_account = ''
					}
					app.takeover_binding_id = target.key()
				}
			}
			if app.show_database_relay { app.load_takeover_database_choices() }
		}
		'takeover_start', 'takeover_stop', 'takeover_status', 'takeover_prepare', 'takeover_database_start', 'takeover_database_stop' {
			action := match event {
				'takeover_start' { host.Action.takeover_auto_start }
				'takeover_stop' { host.Action.takeover_stop }
				'takeover_prepare' { host.Action.takeover_prepare }
				'takeover_database_start' { host.Action.database_relay_start }
				'takeover_database_stop' { host.Action.database_relay_stop }
				else { host.Action.takeover_status }
			}
			target := app.selected_takeover_target()
			if app.takeover_current_application() == none {
				app.notice = '应用选择或身份已变化，请返回应用详情重新打开本地接管。'
				return true
			}
			if event in ['takeover_start', 'takeover_prepare', 'takeover_database_start'] && target.binding.installation_id == '' {
				app.notice = '请先关联当前应用的远端安装，再配置或开启接管。'
				return true
			}
			if event == 'takeover_stop' && !takeover_matches_target(app.snapshot.takeover_status, target) {
				app.notice = '当前接管不属于所选应用安装，未发送结束请求。'
				return true
			}
            servers := app.remote_servers.filter(it.id == target.binding.server_id)
			session := app.server_sessions[target.binding.server_id] or { app.server_snapshot }
            if event in ['takeover_start', 'takeover_database_start'] && (servers.len != 1 || !session.connected || session.server_id != target.binding.server_id) {
                app.notice = '请先在「连接与服务器」连接目标主机。'
                return true
            }
			open_app_id := target.open_app_id
            automatic := if servers.len == 1 { host.AutoTakeoverTarget{worker:app.server_worker,server:servers[0],binding:target.binding,open_app_id:if event == 'takeover_database_start' { '' } else { open_app_id }} } else {host.AutoTakeoverTarget{}}
			if event == 'takeover_start' && app.default_relay_binding.target_id == target.binding.environment_id
				&& (isnil(app.default_relay) || app.default_relay_state != 'registered') {
				app.notice = '本机 Relay 尚未连接。'
				return true
			}
			default_relay := if event == 'takeover_start' && !isnil(app.default_relay)
				&& app.default_relay_binding.target_id == target.binding.environment_id { app.default_relay } else { unsafe { nil } }
			next := app.sequence + 1
			select {
			app.worker.commands <- host.Command{ action: action, sequence: next, project: app.projects[app.selected], binary: app.binary, default_relay: default_relay, auto_takeover: automatic, database_resource_id: if event == 'takeover_database_start' { app.selected_takeover_database(target) } else { '' }, takeover: host.TakeoverSelection{ application_id: target.binding.app_id, installation_id: target.binding.installation_id, component: target.binding.component, local_engine_id: target.local_engine, relay_id: app.takeover_relay.trim_space(), open_app_id: open_app_id, accounts: [app.takeover_account.trim_space()] } } {
					app.sequence = next
                    app.notice = ''
                    if event in ['takeover_start', 'takeover_stop', 'takeover_database_start', 'takeover_database_stop'] {
						app.takeover_auto_sequence = next
						app.takeover_progress = if event.ends_with('stop') { '正在结束并回收本次 Relay…' } else { '正在准备 Relay…' }
					}
				}
				else {
					app.notice = '工作台正在处理操作，请稍后重试。'
				}
			}
		}
		else {}
	}
	return true
}

fn takeover_view(app &Workshop, width f64) []ui.Element {
	status := if app.snapshot.takeover_relay_id == app.takeover_relay.trim_space() {
		app.snapshot.takeover_status
	} else {
		host.TakeoverStatus{}
	}
	target := app.selected_takeover_target()
	owned := takeover_matches_target(status, target)
	context_valid := app.takeover_current_application() != none
	ready := app.snapshot.phase == .running
	busy := app.takeover_auto_sequence > 0 || app.snapshot.sequence < app.sequence
 can_start := !busy && app.snapshot.phase !in [.starting,.stopping] && !status.active && status.local_in_flight == 0
		&& target.open_app_id != '' && app.takeover_account.trim_space() != ''
		&& context_valid && target.binding.installation_id != '' && app.snapshot.database_relay_installation == ''
	mut elements := [
		label('takeover_title', '远端调试 / 本地接管', 0, 26, width - 120, 24, workbench_colors.ink),
		back_button('takeover_close', '返回应用', width - 100, 26, 100, !busy),
		ui.label('takeover_intro', '只接管当前应用中指定账号的请求；其他应用继续远端执行。本地运行环境仍共用进程，启动会运行其中全部应用。', ui.rect(0, 82, width, 48), ui.TextStyle{ size: 12, color: workbench_colors.muted, lines: 2 }),
		state_notice('takeover_state', if busy { '正在准备本地接管' } else if !ready {
			'本地运行环境未启动'
		} else if !status.known {
			'接管状态未确认'
		} else if status.active && !owned {
			'此 Relay 正被其他应用接管'
		} else if status.active {
			'指定账号正在本地执行'
		} else {
			'远端执行'
		}, if busy { app.takeover_progress } else if app.notice != '' {
			app.notice
		} else if !ready {
			'填写认证应用和账号后，点击开启即可自动启动本地环境、复用或创建 Relay。首次配置会重启两端运行环境。'
		} else if !status.known {
			'开启接管时自动检查两端 Relay 和应用身份，无需手工配置。'
		} else if status.active && !owned {
			'当前接管的应用安装与本页目标不一致；请回到对应应用结束接管，避免影响其他应用。'
		} else if status.active {
			status.open_app_id + ' · ' + status.accounts.join(', ') + ui_text('。最长 15 分钟；结束、到期或断线后，新请求恢复远端执行。')
		} else {
			ui_text('后续请求由远端执行。') + if status.local_in_flight > 0 {
				ui_text('本地正在收尾，请稍后再开启。')
			} else {
				''
			} + ui_text('上次检查 ') + status.checked_at
		}, ui.rect(0, 148, width, 96), if app.notice != '' || (status.active && !owned) {
			'warning'
		} else if status.known && status.active {
			'good'
		} else {
			'info'
		}),
		label('takeover_relay_label', 'Relay 连接 · 自动管理', 0, 270, width, 12, workbench_colors.ink),
		label('takeover_relay_auto', if app.default_relay_binding.target_id != '' && app.default_relay_binding.target_id == target.binding.environment_id { app.default_relay_caption() } else if app.takeover_relay == '' { '优先复用现有连接，缺少时自动创建。' } else { app.takeover_relay + ui_text(' · SSH 加密转发') }, 0, 300, width - 156, 12, workbench_colors.muted),
		button('takeover_status', '检查连接', width - 140, 294, 140, false, ready && !busy && app.takeover_relay != ''),
		label('takeover_account_label', '账号标识', 0, 438, width, 12, workbench_colors.ink),
		input('takeover_account', app.takeover_account, '远端认证确认的用户标识', 0, 462, width, !status.active && !busy),
		ui.label('takeover_identity_hint', '两项标识须与应用认证适配器提供的身份一致，仅接管该账号的请求。', ui.rect(0, 512, width, 42), ui.TextStyle{ size: 12, color: workbench_colors.muted, lines: 2 }),
		button(if status.active { 'takeover_stop' } else { 'takeover_start' }, if status.active {
			'结束本地接管'
		} else if busy { '正在准备…' } else {
			'开启本地接管'
		}, 0, 574, 164, true, if status.active {
			ready && owned && context_valid && !busy
		} else {
			can_start
		}),
		button('takeover_monitor', '实时日志…', 180, 574, 144, false, ready),
		ui.label('takeover_rules', '接管期间会读写远端真实数据库。已转交本地的请求遇到超时或断线会明确失败，不会再次在远端执行。', ui.rect(0, 632, width, 64), ui.TextStyle{ size: 12, color: workbench_colors.muted, lines: 3 }),
	]
	open_app_label := if target.open_app_id != '' {
		ui_text('开放平台应用标识') + ' · ' + target.open_app_id
	} else {
		ui_text('绑定应用缺少 open_app_id，请配置 takeover.json。')
	}
	elements << label('takeover_open_app_id', open_app_label, 0, 378, width, 12, workbench_colors.muted)

	if app.show_database_relay {
		elements = database_relay_elements(app, target, app.snapshot.takeover_status, context_valid, busy, width)
	}

	targets := app.takeover_targets()
	scope_offset := if targets.len == 1 { 176.0 } else { 272.0 }
	mut scoped := []ui.Element{}
	for element in elements {
		scoped << if element.frame.y >= 148 {
			ui.Element{ ...element, frame: ui.Rect{ ...element.frame, y: element.frame.y + scope_offset } }
		} else {
			element
		}
	}
	application := app.takeover_current_application() or { host.RuntimeApplication{} }
	local := if application.id != '' {
		app.workspace_name() + ' / ' + application.id
	} else {
		ui_text('应用选择或身份已变化，请重新选择。')
	}
	remote := if target.binding.installation_id != '' {
		target.label
	} else {
		ui_text('尚未选择远端安装')
	}

	scoped << ui.view('takeover_application_scope', ui.rect(0, 142, width, 160), ui.BoxStyle{ bg: workbench_colors.sidebar, radius: 8 }, [
		ui.label('takeover_scope_title', ui_text('当前应用 · ') + app.takeover_application_id, ui.rect(16, 12, width - 32, 24), ui.TextStyle{ size: 13, bold: true, color: workbench_colors.ink }),
		ui.label('takeover_local_scope', ui_text('本地：') + local, ui.rect(16, 40, width - 32, 36), ui.TextStyle{ size: 12, color: workbench_colors.ink, lines: 2 }),
		label('takeover_engine_scope', ui_text('执行器：') + application.engines.filter(it.kind == 'vjsx').map(it.id).join(', '), 16, 78, width - 32, 12, workbench_colors.muted),
		ui.label('takeover_remote_scope', ui_text('远端：') + remote, ui.rect(16, 108, width - 32, 42), ui.TextStyle{ size: 12, color: workbench_colors.ink, lines: 2 }),
	])
	if targets.len == 0 {
		scoped << state_notice('takeover_binding_missing', '尚未关联当前应用的远端安装',
			if !context_valid {
				'应用选择或身份已变化，请返回应用详情重新打开本地接管。'
			} else if application.identity.app_id == '' {
				'当前应用缺少可靠身份，请先在应用详情中迁移旧安装身份。'
			} else {
				'请在远端应用详情中关联同一份源码；这里只显示当前应用 UUID 和执行器匹配的安装。'
			},
			ui.rect(0, 316, width, 82), 'warning')
	} else if targets.len > 1 {
		title := if target.binding.installation_id == '' {
			ui_text('请选择当前应用的远端安装')
		} else {
			target.label
		}
		scoped << label('takeover_binding_label', '选择远端安装', 0, 316, width, 12, workbench_colors.muted)
		mut choices := if target.binding.installation_id == '' { [title] } else { []string{} }
		choices << targets.map(it.label)
		scoped << form_select('takeover_binding', title, choices, ui.rect(0, 340, width, 36), !status.active && !busy && status.local_in_flight == 0)
	}
	elements = scoped.clone()

	if !ready && !app.show_database_relay {
		mut shifted := []ui.Element{}
		for element in elements {
			shifted << if element.frame.y >= (148.0 + scope_offset) {
				ui.Element{ ...element, frame: ui.Rect{ ...element.frame, y: element.frame.y + 54 } }
			} else {
				element
			}
		}
		shifted << button('takeover_runtime_start', if app.snapshot.phase == .starting {
			'正在启动…'
		} else {
			'启动本地运行环境'
		}, 0, 148.0 + scope_offset, 188, true, !busy && context_valid && app.environment_id == '' && app.local_command_enabled('start'))
		return shifted
	}
	return elements
}

fn (app &Workshop) takeover_current_application() ?host.RuntimeApplication {
	if app.environment_id != '' || app.selected < 0 || app.selected >= app.projects.len || app.projects[app.selected].config_path != app.takeover_config_path {
		return none
	}
	for application in app.workspace_data().applications {
		if application.id == app.takeover_application_id && application.identity_error == '' && application.identity.app_id == app.takeover_application_uuid {
			return application
		}
	}
	return none
}

fn (app &Workshop) takeover_targets() []host.TakeoverApplicationTarget {
	application := app.takeover_current_application() or { return []host.TakeoverApplicationTarget{} }
	targets := host.takeover_application_targets(app.takeover_config_path) or { return []host.TakeoverApplicationTarget{} }
	return host.takeover_targets_for_application(targets, application)
}

fn (app &Workshop) selected_takeover_target() host.TakeoverApplicationTarget {
	targets := app.takeover_targets()
	for target in targets { if target.key() == app.takeover_binding_id { return target } }
	return if targets.len == 1 { targets[0] } else { host.TakeoverApplicationTarget{} }
}

fn takeover_matches_target(status host.TakeoverStatus, target host.TakeoverApplicationTarget) bool {
	return target.binding.installation_id != '' && status.application_id == target.binding.app_id && status.installation_id == target.binding.installation_id
}

fn (mut app Workshop) load_takeover_database_choices() {
	target := app.selected_takeover_target()
	app.takeover_database_options = if target.local_engine == '' { []string{} } else {
		host.takeover_database_resources(app.takeover_config_path, target.local_engine, '') or { []string{} }
	}
}

fn (app &Workshop) takeover_database_choices(target host.TakeoverApplicationTarget) []string {
	if target.local_engine == '' { return [] }
	if app.snapshot.database_relay_installation == target.binding.installation_id && target.binding.installation_id != '' {
		return app.snapshot.database_relay_resources
	}
	return app.takeover_database_options
}

fn (app &Workshop) selected_takeover_database(target host.TakeoverApplicationTarget) string {
	choices := app.takeover_database_choices(target)
	if app.takeover_database_id in choices { return app.takeover_database_id }
	return if choices.len == 1 { choices[0] } else { '' }
}

fn database_relay_elements(app &Workshop, target host.TakeoverApplicationTarget, status host.TakeoverStatus, valid bool, busy bool, width f64) []ui.Element {
	installation := app.snapshot.database_relay_installation
	opened := installation != ''
	owned := opened && installation == target.binding.installation_id
	temporary := app.snapshot.database_relay_takeover
	choices := app.takeover_database_choices(target)
	selected := app.selected_takeover_database(target)
	mut rows := [
		label('database_relay_title', '连接远端数据库', 0, 26, width - 120, 24, workbench_colors.ink),
		back_button('takeover_close', '返回', width - 100, 26, 100, !busy),
		ui.label('database_relay_intro', '连接后，当前应用可以读写所选远端 MySQL。连接和断开会短暂重启两端运行环境。', ui.rect(0, 82, width, 54), ui.TextStyle{size: 12, color: workbench_colors.muted, lines: 3}),
		state_notice('database_relay_state', if busy { '正在处理' } else if owned && temporary {
			'由本地接管管理'
		} else if owned && app.snapshot.database_relay_ready {
			'数据库已连接'
		} else if owned {
			'数据库连接待回收'
		} else if opened {
			'其他应用已创建数据库 Relay'
		} else {
			'数据库未连接'
		}, if busy { app.takeover_progress } else if app.notice != '' { app.notice } else if owned && temporary {
			'结束本地接管即可关闭数据库 Relay。'
		} else if opened && !owned {
			'请选择打开该连接的应用和远端安装。'
		} else {
			'关闭时恢复原本的本地数据库绑定。'
		}, ui.rect(0, 148, width, 100), 'info'),
	]
	if choices.len > 0 {
		title := if selected == '' { ui_text('请选择数据库') } else { selected }
		mut options := if selected == '' { [title] } else { []string{} }
		options << choices
		rows << label('database_relay_resource_label', 'MySQL 数据库', 0, 256, width, 12, workbench_colors.muted)
		rows << form_select('takeover_database_resource', title, options, ui.rect(0, 276, width, 36), !opened && !busy)
	} else {
		rows << label('database_relay_resource_empty', '当前应用没有可连接的 MySQL 数据库。', 0, 266, width, 12, workbench_colors.muted)
	}
	rows << button('takeover_database_start', '连接数据库', 0, 328, 144, true,
		valid && !busy && selected != '' && !status.active && app.snapshot.phase !in [.starting, .stopping]
		&& (!opened || (owned && !temporary && app.snapshot.database_relay_ready)))
	if opened {
		rows << button('takeover_database_stop', '断开数据库', 156, 328, 144, false,
			valid && !busy && owned && (!temporary || !status.active))
	}
	return rows
}
