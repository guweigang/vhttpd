module main

import host
import ui

fn (mut app Workshop) deployment_command(action host.ServerAction, build_frontend bool) {
	if app.deployment_local < 0 || app.deployment_local >= app.projects.len { return }
	next := app.server_sequence + 1
	command := host.ServerCommand{ sequence: next, action: action, build_frontend: build_frontend, server: app.server_snapshot.server, project_id: app.deployment_remote, local_project: app.projects[app.deployment_local], deployment_id: app.server_snapshot.deployment_preview.id }
	select {
		app.server_worker.commands <- command {
			app.server_sequence = next
			app.server_busy = true
		}
		else {
		}
	}
}

fn (app &Workshop) deployment_running() bool {
	return app.server_snapshot.deployments.any(!it.finished())
}

fn (mut app Workshop) handle_deployment_event(event string) bool {
	if event == 'deploy_open' {
		app.show_deployment = true
		app.deployment_local = if app.selected >= 0 && app.selected < app.projects.len {
			app.selected
		} else {
			0
		}
		app.deployment_remote = app.remote_id
		if !app.remote_profiles.any(it.id == app.deployment_remote) && app.remote_profiles.len > 0 {
			app.deployment_remote = app.remote_profiles[0].id
		}
		return true
	}
	if !event.starts_with('deploy_') { return false }
	if event == 'deploy_close' {
		if !app.server_busy {
			if app.server_snapshot.deployment_preview.id != '' {
				app.deployment_command(.discard_deploy, false)
			}
			app.show_deployment = false
		}
		return true
	}
	if app.server_busy || app.server_snapshot.busy || app.deployment_running() { return true }
	if event.starts_with('deploy_local_') {
		app.deployment_local = event.all_after('deploy_local_').int()
		if app.server_snapshot.deployment_preview.id != '' {
			app.deployment_command(.discard_deploy, false)
		}
	} else if event.starts_with('deploy_target_') {
		app.deployment_remote = event.all_after('deploy_target_')
		if app.server_snapshot.deployment_preview.id != '' {
			app.deployment_command(.discard_deploy, false)
		}
	} else if event in ['deploy_prepare', 'deploy_build_prepare'] {
		app.deployment_command(.prepare_deploy, event == 'deploy_build_prepare')
	} else if event == 'deploy_connect' {
		for p in app.remote_profiles {
			if p.id == app.deployment_remote {
				app.select_remote_profile(p)
				app.show_deployment = false
				app.show_remote = true
				app.show_servers = false
				app.show_runtime = false
				app.connect_remote_project(p)
				break
			}
		}
	} else if event == 'deploy_commit' {
		preview := app.server_snapshot.deployment_preview
		selected := app.remote_profiles.filter(it.id == app.deployment_remote)
		if preview.id != '' && selected.len == 1 && preview.config_path == selected[0].config_path && ui_confirm_action('部署并重启应用', '将把整个工程（包含全部应用、静态资源和 include）一起部署到 ' + selected[0].name + '。远端端口与认证保持不变；目标运行环境中的全部应用会短暂中断，失败时恢复原工程。', '部署并重启', true) {
			app.deployment_command(.deploy, false)
		}
	}
	return true
}

fn application_deployment_view(app &Workshop, width f64) []ui.Element {
	mut rows := [
		label('deploy_title', '部署工程到运行环境', 0, 30, width - 120, 24, workbench_colors.ink),
		back_button('deploy_close', '返回运行环境', width - 110, 29, 110, !app.server_busy),
		label('deploy_help', '当前按整个工程部署，包含其中全部应用；不是单个应用的独立发布。', 0, 72, width, 12, workbench_colors.muted),
	]
	mut y := 115.0
	enabled := !app.server_busy && !app.server_snapshot.busy && !app.deployment_running()
	rows << label('deploy_source_title', '源工程 · 源码、静态资源与 include', 0, y, width, 14, workbench_colors.ink)
	y += 34
	if app.projects.len > 0 {
		mut items := []ui.ListItem{cap: app.projects.len}
		for i, project in app.projects {
			items << ui.ListItem{id: 'deploy_local_${i}', title: project.name, enabled: enabled}
		}
		height := workbench_item_list_height(items, 220)
		if list := workbench_item_list('workbench_list_deploy_sources', ui_text('源工程 · 源码、静态资源与 include'),
			ui.rect(0, y, width, height), items, 'deploy_local_${app.deployment_local}') {
			rows << list
			y += height + 8
		}
	}
	rows << label('deploy_target_title', '目标运行环境 · 共用 vhttpd 进程', 0, y + 8, width, 14, workbench_colors.ink)
	y += 46
	if app.remote_profiles.len > 0 {
		items := app.remote_profiles.map(ui.ListItem{
			id: 'deploy_target_' + it.id
			title: it.name
			description: it.ssh_host
			enabled: enabled
		})
		height := workbench_item_list_height(items, 220)
		if list := workbench_item_list('workbench_list_deploy_targets', ui_text('目标运行环境 · 共用 vhttpd 进程'),
			ui.rect(0, y, width, height), items, 'deploy_target_' + app.deployment_remote) {
			rows << list
			y += height + 8
		}
	}
	targets := app.remote_profiles.filter(it.id == app.deployment_remote)
	connected := targets.len == 1 && app.server_snapshot.connected && app.server_snapshot.server_id == targets[0].server_id
	if !connected {
		rows << state_notice('deploy_connection', '先连接目标服务器', '选择远端实例后，连接其服务器。密码只在本次会话使用。', ui.rect(0, y + 8, width, 88), 'info')
		y += 110
		rows << button('deploy_connect', '连接目标实例', 0, y, 160, true, targets.len == 1 && enabled)
		return rows
	}
	rows << state_notice('deploy_boundary', '保留远端运行环境', '保留监听地址、端口与认证；不覆盖 .env、日志、数据库、运行包和工作台状态。首版要求监听标识及协议一致；符号链接或目录外来源需先整理为项目内文件。', ui.rect(0, y + 8, width, 110), 'info')
	y += 136
	if app.server_busy || app.server_snapshot.busy {
		rows << state_notice('deploy_busy', '正在处理部署操作', '正在准备预览或提交部署，请稍候；执行结果会同步到这里。', ui.rect(0, y, width, 88), 'info')
		y += 106
	}
	source_selected := app.deployment_local >= 0 && app.deployment_local < app.projects.len
	can_preview := enabled && source_selected && targets.len == 1
	if source_selected && host.has_frontend_build(app.projects[app.deployment_local].workdir) {
		rows << button('deploy_build_prepare', '构建前端并预览', 0, y, 180, true, can_preview)
		rows << button('deploy_prepare', '直接预览', 192, y, 112, false, can_preview)
	} else {
		rows << button('deploy_prepare', '预览并校验部署', 0, y, 175, true, can_preview)
	}
	y += 52
	if app.server_snapshot.error {
		rows << state_notice('deploy_error', '预检或操作未完成', app.server_snapshot.message, ui.rect(0, y, width, 110), 'danger')
		y += 128
	}
	preview := app.server_snapshot.deployment_preview
	if preview.id != '' && targets.len == 1 && preview.config_path == targets[0].config_path {
		changed := preview.files.filter(it.action != 'unchanged')
		rows << label('deploy_preview_title', '整项目预检通过 · ${changed.len} 个文件变更', 0, y, width, 16, workbench_colors.ink)
		y += 34
		for i, file in changed {
			if i >= 40 {
				rows << label('deploy_more', '其余 ${changed.len - 40} 个文件同属本次部署包。', 0, y, width, 12, workbench_colors.muted)
				y += 30
				break
			}
			rows << label('deploy_file_${i}', (match file.action {
				'add' { '新增' }
				'replace' { '替换' }
				'delete' { '移除' }
				else { '未变更' }
			}) + ' · ' + file.path, 0, y, width, 12, workbench_colors.ink)
			y += 28
		}
		rows << label('deploy_preserved', '远端环境字段保留；凭据不在预览中展示。', 0, y + 4, width, 12, workbench_colors.muted)
		y += 42
		rows << button('deploy_commit', '部署并重启', 0, y, 175, true, enabled)
		y += 52
	}
	if targets.len == 1 {
		for status in app.server_snapshot.deployments {
			if status.config_path == targets[0].config_path {
				tone := if status.phase == 'completed' {
					'good'
				} else if status.phase in ['rollback_failed', 'failed'] {
					'danger'
				} else if status.phase == 'rolled_back' {
					'warning'
				} else {
					'info'
				}
				rows << state_notice('deployment_status', host.application_deployment_title(status), if status.error == '' {
					'远端执行部署与恢复，断开 SSH 后仍会继续。完成后按整个项目检查生效。'
				} else {
					host.application_deployment_hint(status.error)
				}, ui.rect(0, y, width, 110), tone)
				y += 128
				rows << ui.label('deployment_log', '远端日志：' + status.config_path.all_before_last('/') + '/.desktop-deployments/' + status.id + '/runtime.log', ui.rect(0, y, width, 60), ui.TextStyle{ size: 11, color: workbench_colors.muted, lines: 3 })
				y += 72
			}
		}
	}
	return rows
}
