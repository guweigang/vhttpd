module main

import host
import os
import ui2

const runtime_releases_list_id = 'runtime_release_list'

struct RuntimeCatalogResult {
	choices []host.RuntimeDownload
	platform string
	target string
	error string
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
	if app.runtime_catalog_busy { return }
	platform := app.download_platform()
	app.runtime_catalog_error = ''
	app.runtime_selected_tag = ''
	app.runtime_downloads = []host.RuntimeDownload{}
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
	app.runtime_selected_tag = ''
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
	return !app.runtime_busy && app.snapshot.pid == 0 && app.snapshot.phase !in [.starting, .stopping]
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
	if app.runtime_catalog_busy || app.runtime_selected_tag == '' { return false }
	if !app.runtime_downloads.any(it.tag == app.runtime_selected_tag && it.platform == app.download_platform()) { return false }
	if app.runtime_server_id == '' { return app.can_start_local_runtime_download() }
	return app.server_snapshot.connected && !app.server_busy && !app.server_snapshot.busy && app.remote_servers.any(it.id == app.runtime_server_id && it == app.server_snapshot.server)
}

fn (mut app Workshop) handle_runtime_catalog_event(event string) bool {
	if event == 'runtime_ref' { app.runtime_catalog_ref = ui2.text(event); app.runtime_selected_tag = ''; return true }
	if event == 'runtime_catalog_close' { app.show_runtime_downloads = false; return true }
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
		app.show_runtime_downloads = false
		if app.runtime_server_id != '' { app.server_command(.install, ''); return true }
		app.start_local_runtime_download(app.runtime_selected_tag)
		return true
	}
	return false
}

fn runtime_downloads_view(app &Workshop, width f64) []ui2.Element {
	busy := app.runtime_catalog_busy
	mut rows := [label('runtime_download_heading', '选择运行包版本', 0, 0, width, 20, workbench_colors.ink),
		label('runtime_download_platform', app.download_platform() + ' · 公开下载，无需 GitHub 登录', 0, 32, width, 11, workbench_colors.muted),
		ui2.Element{...input('runtime_ref', app.runtime_catalog_ref, '版本号或官方 Release 链接', 0, 62, width - 90, !busy), submit_id: 'runtime_catalog_load'},
		button(if busy { 'runtime_catalog_cancel' } else { 'runtime_catalog_load' }, if busy { '取消' } else { '查询' }, width - 78, 62, 78, false, true)]
	mut channels := []ui2.TabBarItem{}
	for i, channel in ['all', 'stable', 'development'] {
		channels << ui2.TabBarItem{
			id: channel
			label: ui_text(['全部', '稳定版', '开发版'][i])
			action_id: 'runtime_channel_' + channel
			enabled: !busy
		}
	}
	channel_width := if width < 330 { width } else { 330.0 }
	if filter := workbench_tab_bar('runtime_channel_filter', ui_text('版本渠道'), channels,
		app.runtime_catalog_channel, ui2.rect(0, 112, channel_width,
			ui2.tab_bar_height(.segmented, .medium)), .segmented) {
		rows << filter
	}
	mut choices := []ui2.ListItem{}
	mut selected_release := ''
	for i, choice in app.runtime_downloads {
		id := 'runtime_release_${i}'
		choices << ui2.ListItem{
			id: id
			title: choice.tag
			description: ui_text(if choice.channel == 'stable' { '稳定版' } else { '开发版 · 预发布' }) + ' · ' + choice.published_at.all_before('T')
			enabled: !busy
		}
		if app.runtime_selected_tag == choice.tag { selected_release = id }
	}
	compact := choices.len == 0 && !busy && app.runtime_catalog_error == ''
	notice_y := if choices.len == 0 { 158.0 } else { 358.0 }
	notice_height := 80.0
	if compact {
		if empty := ui2.empty_state(ui2.EmptyStateConfig{
			id: 'runtime_catalog_empty'
			frame: ui2.rect(0, 158, width, 120)
			title: ui_text('暂无可安装版本')
			description: ui_text('仅列出包含完整运行包和校验文件的公开版本。可指定旧版本，或选择本地包。')
			theme: workbench_component_theme
		}) {
			rows << empty
		}
	} else {
		if choices.len > 0 {
			if list := workbench_item_list(runtime_releases_list_id, ui_text('选择运行包版本'),
				ui2.rect(0, 158, width, 180), choices, selected_release) {
				rows << list
			}
		}
		rows << state_notice('runtime_catalog_notice', if busy { '正在读取版本列表' } else if app.runtime_catalog_error != '' { '版本查询未完成' } else { '选择后再安装' }, if app.runtime_catalog_error != '' { app.runtime_catalog_error } else if app.runtime_selected_tag != '' { app.runtime_selected_tag } else { '最近 30 个公开版本，按目标平台筛选。开发版来自通过 CI 的预发布。' }, ui2.rect(0, notice_y, width, notice_height), if app.runtime_catalog_error != '' { 'warning' } else { 'info' }, busy)
	}
	install_y := if compact { 296.0 } else { notice_y + notice_height + 22 }
	rows << button('runtime_install_selected', if app.runtime_server_id == '' {'安装并设为本机默认版本'} else {'下载到此主机的运行包库'}, 0, install_y, width, true, app.can_install_selected_runtime())
	rows << ui2.label('runtime_download_hint', if app.runtime_server_id == '' {'安装前校验 SHA256 和完整性，安装后用于之后启动的本机运行环境。'} else {'安装前校验 SHA256 和兼容性。下载完成后，回到运行包页选择运行环境并确认切换。'}, ui2.rect(0, install_y + 50, width, 52), ui2.TextStyle{size: 11, color: workbench_colors.muted, lines: 3})
	return rows
}
