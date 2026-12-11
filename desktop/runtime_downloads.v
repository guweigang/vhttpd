module main

import host
import os
import ui

const runtime_releases_list_id = 'runtime_release_list'

struct RuntimeCatalogResult {
	choices []host.RuntimeDownload
	platform string
	target string
	error string
}

struct RuntimeCatalogInstall {
mut:
	tag string
	target string
	sequence u64
	finished bool
	error bool
	message string
}

fn (install RuntimeCatalogInstall) pending() bool {
	return install.tag != '' && !install.finished
}

fn (app &Workshop) selected_catalog_install() RuntimeCatalogInstall {
	install := app.runtime_catalog_install
	if install.target == app.runtime_server_id && install.tag == app.runtime_selected_tag {
		return install
	}
	return RuntimeCatalogInstall{}
}

fn (mut app Workshop) finish_catalog_install(failed bool, message string) {
	app.runtime_catalog_install.finished = true
	app.runtime_catalog_install.error = failed
	app.runtime_catalog_install.message = message
}

fn (mut app Workshop) receive_remote_catalog_install(target string, status host.ServerSnapshot) {
	install := app.runtime_catalog_install
	if !install.pending() || install.target == '' || install.target != target
		|| install.sequence == 0 {
		return
	}
	result := status.runtime_result
	if install.sequence != result.sequence || result.action != 'install' {
		if status.sequence >= install.sequence && !status.connected && !status.busy {
			app.finish_catalog_install(true, status.message)
		}
		return
	}
	app.finish_catalog_install(result.error, result.message)
	// The package may initialize the host's first environment. Keep the
	// catalog in view and let the user open the new environment from the list.
	if status.created.id != '' {
		app.server_created_ids[target] = status.created.id
	}
}

fn (app &Workshop) download_platform() string {
	if app.runtime_server_id == '' { return host.local_runtime_platform() }
	if app.server_snapshot.connected && app.server_snapshot.server_id == app.runtime_server_id { return app.server_snapshot.platform }
	return ''
}

fn runtime_catalog_task(platform string, target string, channel string, specified string, job host.RuntimeJob, results chan RuntimeCatalogResult) {
	choices := host.runtime_catalog(platform, channel, specified, job) or {
		results <- RuntimeCatalogResult{platform: platform, target: target, error: err.msg()}
		return
	}
	results <- RuntimeCatalogResult{platform: platform, target: target, choices: choices}
}

fn (mut app Workshop) load_runtime_catalog() {
	if app.runtime_catalog_busy || app.runtime_catalog_install.pending() { return }
	platform := app.download_platform()
	app.runtime_catalog_error = ''
	app.runtime_selected_tag = ''
	app.runtime_downloads = []host.RuntimeDownload{}
	app.runtime_catalog_install = RuntimeCatalogInstall{}
	if platform == '' {
		app.runtime_catalog_error = if app.runtime_server_id == '' {
			'当前系统没有可安装的官方运行包。'
		} else {
			'请先连接目标服务器。'
		}
		return
	}
	app.runtime_catalog_busy = true
	app.runtime_catalog_job = host.RuntimeJob{}
	spawn runtime_catalog_task(platform, app.runtime_server_id, app.runtime_catalog_channel, app.runtime_catalog_ref, app.runtime_catalog_job, app.runtime_catalog_results)
}

fn (mut app Workshop) open_runtime_downloads() {
	app.show_runtime_downloads = true
	app.load_runtime_catalog()
}

fn (mut app Workshop) poll_runtime_catalog() {
	select {
		result := <-app.runtime_catalog_results {
			app.runtime_catalog_busy = false
			if result.target != app.runtime_server_id || result.platform != app.download_platform() {
				if app.show_runtime_downloads { app.load_runtime_catalog() }
				return
			}
			app.runtime_downloads = result.choices
			app.runtime_catalog_error = result.error
		}
		else {}
	}
}

fn (app &Workshop) can_start_local_runtime_download() bool {
	return app.can_change_default_runtime()
}

fn (mut app Workshop) start_local_runtime_download(tag string) {
	if !app.can_start_local_runtime_download() { return }
	app.runtime_busy = true
	app.runtime_error = false
	app.runtime_job = host.RuntimeJob{}
	app.runtime_message = '正在下载 ' + tag + '…'
	spawn runtime_download_task(tag, os.executable(), app.runtime_results, app.runtime_job)
}

fn (app &Workshop) can_install_selected_runtime() bool {
	if app.runtime_catalog_busy || app.runtime_catalog_install.pending() || app.runtime_selected_tag == '' { return false }
	install := app.selected_catalog_install()
	if install.finished && !install.error { return false }
	if !app.runtime_downloads.any(it.tag == app.runtime_selected_tag && it.platform == app.download_platform()) { return false }
	if app.runtime_server_id == '' { return app.can_start_local_runtime_download() }
	return app.server_snapshot.connected && !app.server_busy && !app.server_snapshot.busy && app.remote_servers.any(it.id == app.runtime_server_id && it == app.server_snapshot.server)
}

fn (mut app Workshop) handle_runtime_catalog_event(event string) bool {
	if event == 'runtime_catalog_close' { app.show_runtime_downloads = false; return true }
	if app.runtime_catalog_install.pending() && (event in ['runtime_ref', 'runtime_catalog_load', 'runtime_catalog_cancel']
		|| event.starts_with('runtime_channel_') || event.starts_with('runtime_release_')) {
		return true
	}
	if event == 'runtime_ref' { app.runtime_catalog_ref = ui.text(event); app.runtime_selected_tag = ''; return true }
	if event == 'runtime_catalog_cancel' { select { app.runtime_catalog_job.cancel <- true {} else {} }; return true }
	if event == 'runtime_catalog_load' {
		if app.runtime_catalog_ref.trim_space() != '' { app.runtime_catalog_channel = 'all' }
		app.load_runtime_catalog()
		return true
	}
	if event.starts_with('runtime_channel_') {
		if app.runtime_catalog_busy { return true }
		app.runtime_catalog_channel = event.all_after('runtime_channel_')
		app.runtime_catalog_ref = ''
		app.load_runtime_catalog()
		return true
	}
	if event.starts_with('runtime_release_') {
		if app.runtime_catalog_busy { return true }
		index := event.all_after('runtime_release_').int()
		if index >= 0 && index < app.runtime_downloads.len { app.runtime_selected_tag = app.runtime_downloads[index].tag }
		return true
	}
	if event == 'runtime_install_selected' {
		if !app.can_install_selected_runtime() { return true }
		app.runtime_catalog_install = RuntimeCatalogInstall{tag: app.runtime_selected_tag, target: app.runtime_server_id}
		if app.runtime_server_id == '' {
			app.start_local_runtime_download(app.runtime_selected_tag)
		} else {
			previous := app.server_sequence
			app.server_command(.install, '')
			if app.server_sequence == previous {
				app.finish_catalog_install(true, app.remote_message)
			} else {
				app.runtime_catalog_install.sequence = app.server_sequence
			}
		}
		return true
	}
	return false
}

fn runtime_downloads_view(app &Workshop, width f64) []ui.Element {
	busy := app.runtime_catalog_busy
	install := app.selected_catalog_install()
	install_pending := install.pending()
	editable := !busy && !app.runtime_catalog_install.pending()
	mut rows := [label('runtime_download_heading', '选择运行包版本', 0, 0, width, 20, workbench_colors.ink),
		label('runtime_download_platform', app.download_platform() + ' · 公开下载，无需 GitHub 登录', 0, 32, width, 11, workbench_colors.muted),
		ui.Element{...input('runtime_ref', app.runtime_catalog_ref, '版本号或官方 Release 链接', 0, 62, width - 90, editable), submit_id: 'runtime_catalog_load'},
		button(if busy { 'runtime_catalog_cancel' } else { 'runtime_catalog_load' }, if busy { '取消' } else { '查询' }, width - 78, 62, 78, false, busy || editable)]
	mut channels := []ui.TabBarItem{}
	for i, channel in ['all', 'stable', 'development'] {
		channels << ui.TabBarItem{
			id: channel
			label: ui_text(['全部', '稳定版', '开发版'][i])
			action_id: 'runtime_channel_' + channel
			enabled: editable
		}
	}
	channel_width := if width < 330 { width } else { 330.0 }
	if filter := workbench_tab_bar('runtime_channel_filter', ui_text('版本渠道'), channels,
		app.runtime_catalog_channel, ui.rect(0, 112, channel_width,
			ui.tab_bar_height(.segmented, .medium)), .segmented) {
		rows << filter
	}
	mut choices := []ui.ListItem{}
	mut selected_release := ''
	for i, choice in app.runtime_downloads {
		id := 'runtime_release_${i}'
		choices << ui.ListItem{
			id: id
			title: choice.tag
			description: ui_text(if choice.channel == 'stable' { '稳定版' } else { '开发版 · 预发布' }) + ' · ' + choice.published_at.all_before('T')
			enabled: editable
		}
		if app.runtime_selected_tag == choice.tag { selected_release = id }
	}
	compact := choices.len == 0 && !busy && app.runtime_catalog_error == ''
	notice_y := if choices.len == 0 { 158.0 } else { 358.0 }
	notice_height := 80.0
	if compact {
		if empty := ui.empty_state(ui.EmptyStateConfig{
			id: 'runtime_catalog_empty'
			frame: ui.rect(0, 158, width, 120)
			title: ui_text('暂无可安装版本')
			description: ui_text('仅列出包含完整运行包和校验文件的公开版本。可指定旧版本，或选择本地包。')
			theme: workbench_component_theme
		}) {
			rows << empty
		}
	} else {
		if choices.len > 0 {
			if list := workbench_item_list(runtime_releases_list_id, ui_text('选择运行包版本'),
				ui.rect(0, 158, width, 180), choices, selected_release) {
				rows << list
			}
		}
		if install.tag != '' && !busy && app.runtime_catalog_error == '' {
			detail := if install_pending && install.target == '' { app.runtime_message } else if install_pending {
				install.tag + ' · ' + ui_text('正在下载并校验远端运行包…')
			} else {
				install.message
			}
			rows << state_notice('runtime_catalog_notice', if install_pending { '正在准备运行包' } else if install.error {
				'本次操作未完成'
			} else { '运行包安装完成' }, detail, ui.rect(0, notice_y, width, notice_height),
				if install.error { 'warning' } else if install.finished { 'good' } else { 'info' }, install_pending)
		} else {
			rows << state_notice('runtime_catalog_notice', if busy { '正在读取版本列表' } else if app.runtime_catalog_error != '' { '版本查询未完成' } else { '选择后再安装' }, if app.runtime_catalog_error != '' { app.runtime_catalog_error } else if app.runtime_selected_tag != '' { app.runtime_selected_tag } else { '最近 30 个公开版本，按目标平台筛选。开发版来自通过 CI 的预发布。' }, ui.rect(0, notice_y, width, notice_height), if app.runtime_catalog_error != '' { 'warning' } else { 'info' }, busy)
		}
	}
	install_y := if compact { 296.0 } else { notice_y + notice_height + 22 }
	rows << button('runtime_install_selected', if install_pending { '正在处理…' } else if install.finished && !install.error {
		'运行包安装完成'
	} else if app.runtime_server_id == '' { '安装并设为本机默认版本' } else { '下载到此主机的运行包库' },
		0, install_y, width, true, app.can_install_selected_runtime())
	local_cancel := install_pending && install.target == ''
	if local_cancel { rows << button('runtime_cancel', '取消操作', 0, install_y + 44, 110, false, true) }
	hint_y := install_y + if local_cancel { 94.0 } else { 50.0 }
	rows << ui.label('runtime_download_hint', if app.runtime_server_id == '' {'安装前校验 SHA256 和完整性，安装后用于之后启动的本机运行环境。'} else {'安装前校验 SHA256 和兼容性。下载完成后，回到运行包页选择运行环境并确认切换。'}, ui.rect(0, hint_y, width, 52), ui.TextStyle{size: 11, color: workbench_colors.muted, lines: 3})
	return rows
}
