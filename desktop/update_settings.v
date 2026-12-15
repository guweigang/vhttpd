module main

import host
import os
import ui

struct DesktopUpdateResult {
	update          host.DesktopUpdate
	error           string
	runtime         host.RuntimeDownload
	runtime_current string
	download_path   string
	download_error  string
	install_stage   string
}

fn check_desktop_update_task(runtime_version string, job host.RuntimeJob, results chan DesktopUpdateResult) {
	updates := host.check_software_updates(desktop_version, runtime_version, job) or {
		results <- DesktopUpdateResult{ error: err.msg(), runtime_current: runtime_version }
		return
	}
	results <- DesktopUpdateResult{ update: updates.desktop, runtime: updates.runtime, runtime_current: runtime_version }
}

fn download_workbench_update_task(result DesktopUpdateResult, directory string, job host.RuntimeJob, results chan DesktopUpdateResult) {
	path := host.download_workbench_update(result.update, directory, job) or {
		results <- DesktopUpdateResult{ ...result, download_path: '', download_error: err.msg() }
		return
	}
	results <- DesktopUpdateResult{ ...result, download_path: path, download_error: '' }
}

fn desktop_update_install_target() string {
	$if macos {
		return host.workbench_update_target(os.executable())
	} $else {
		return ''
	}
}

fn (mut app Workshop) start_workbench_update(target string) {
	if app.desktop_update_busy || !app.desktop_update_result.update.can_download() { return }
	if target == '' {
		dirs := ui.open_folder_dialog(title: ui_text('选择 Workbench 安装包存放目录'))
		if dirs.len == 0 { return }
		app.begin_workbench_download()
		spawn download_workbench_update_task(app.desktop_update_result, dirs[0], app.desktop_update_job, app.desktop_update_results)
		return
	}
	$if macos {
		app.begin_workbench_download()
		spawn prepare_workbench_update_task(app.desktop_update_result, target, app.desktop_update_job, app.desktop_update_results)
	}
}

fn (mut app Workshop) begin_workbench_download() {
	app.desktop_update_busy = true
	app.desktop_update_downloading = true
	app.desktop_update_job = host.RuntimeJob{}
	app.desktop_update_result = DesktopUpdateResult{...app.desktop_update_result, download_path: '', download_error: ''}
}

fn (mut app Workshop) start_desktop_update_check() {
	if app.desktop_update_busy { return }
	app.desktop_update_busy = true
	app.desktop_update_result = DesktopUpdateResult{}
	app.desktop_update_checked = false
	app.desktop_runtime_requested = false
	app.desktop_update_job = host.RuntimeJob{}
	runtime_version := if app.runtime_info.ready { app.runtime_info.version } else { '' }
	spawn check_desktop_update_task(runtime_version, app.desktop_update_job, app.desktop_update_results)
}

fn (mut app Workshop) poll_desktop_update() {
	if !app.desktop_update_busy { return }
	for _ in 0 .. 16 {
		select {
			progress := <-app.desktop_update_job.progress {
				app.desktop_update_stage = progress
			}
			else { break }
		}
	}
	select {
		result := <-app.desktop_update_results {
			app.desktop_update_result = result
			app.desktop_update_busy = false
			app.desktop_update_downloading = false
			app.desktop_update_stage = ''
			app.desktop_update_checked = true
			$if macos {
				if result.install_stage != '' {
					host.launch_workbench_installer(result.install_stage) or {
						os.rmdir_all(result.install_stage) or {}
						app.desktop_update_result = DesktopUpdateResult{...result, install_stage: '', download_error: err.msg()}
						return
					}
					quit_workbench()
				}
			}
		}
		else {
		}
	}
}

fn (app &Workshop) desktop_update_status() string {
	result := app.desktop_update_result
	return if app.desktop_update_downloading {
		ui_text(if app.desktop_update_stage != '' { app.desktop_update_stage } else { '正在下载 Workbench 安装包…' })
	} else if app.desktop_update_busy {
		ui_text('正在检查更新…')
	} else if result.error != '' {
		ui_text(result.error)
	} else if result.update.url != '' {
		ui_text('发现新版 Workbench') + ' ' + result.update.version
	} else if app.desktop_update_checked {
		ui_text('当前没有可用的新版 Workbench。')
	} else {
		ui_text('查询 GitHub 上适用于本机的稳定版。')
	}
}

fn (app &Workshop) update_settings_config() ui.SettingsConfig {
	bounds := workbench_bounds()
	width := if bounds.width > 760 { bounds.width } else { 760.0 }
	height := if bounds.height > 660 { bounds.height } else { 660.0 }
	result := app.desktop_update_result
	mut rows := [ui.SettingItem{
		key:         'general.check_now'
		title:       ui_text('软件更新')
		description: app.desktop_update_status()
		kind:        .button
		button_text: ui_text('检查更新')
		disabled:    app.desktop_update_busy
	}]
	if result.update.can_download() {
		can_install := desktop_update_install_target() != ''
		rows << ui.SettingItem{
			key:         'general.download'
			title:       ui_text('Workbench 安装包')
			description: if result.download_error != '' {
				ui_text(result.download_error)
			} else if result.download_path != '' {
				ui_text('SHA256 校验通过，已保存：') + result.download_path
			} else if can_install {
				ui_text('下载并验证新版，安装后自动重启 Workbench。退出时会停止由 Workbench 启动的本机运行环境。')
			} else {
				ui_text('下载并校验 SHA256，保存到你选择的目录。')
			}
			kind:        .button
			button_text: ui_text(if can_install { '下载、安装并重启' } else { '下载安装包…' })
			disabled:    app.desktop_update_busy
		}
	}
	if result.update.url != '' {
		rows << ui.SettingItem{
			key:         'general.open_release'
			title:       ui_text('下载新版')
			description: ui_text('在浏览器中打开此版本的 GitHub 发布页。')
			kind:        .button
			button_text: ui_text('前往 GitHub')
		}
	}
	runtime_version := if app.runtime_info.ready { app.runtime_info.version } else { '' }
	runtime_checked := app.desktop_update_checked && result.runtime_current == runtime_version && result.error == ''
	runtime_available := runtime_checked && result.runtime.tag != ''
	runtime_rows := [ui.SettingItem{
		key:         'general.runtime_update'
		title:       ui_text('vhttpd 运行时')
		description: if app.runtime_busy || app.desktop_runtime_requested {
			ui_text(app.runtime_message)
		} else if runtime_version == '' {
			ui_text('本机运行时版本不可用。')
		} else {
			ui_text('当前版本') + ' ' + runtime_version + ' · ' + if runtime_available {
				ui_text('发现新版') + ' ' + result.runtime.tag + if app.snapshot.pid != 0 {
					' · ' + ui_text('请先停止本机运行环境。')
				} else {
					''
				}
			} else if app.desktop_update_busy && !app.desktop_update_downloading {
				ui_text('正在检查更新…')
			} else if result.error != '' {
				ui_text('检查未完成')
			} else if runtime_checked {
				ui_text('当前没有可用的新版运行包。')
			} else {
				ui_text('检查本机可用的稳定版。')
			}
		}
		kind:        .button
		button_text: ui_text(if runtime_available {
			'下载并安装'
		} else {
			'管理运行包…'
		})
		disabled:    app.desktop_update_busy || app.runtime_busy || (runtime_available && !app.can_start_local_runtime_download())
	}]
	return ui.SettingsConfig{
		id:                  'desktop_update_settings'
		frame:               ui.rect(0, 58, width, height - 58)
		state:               app.desktop_update_settings
		nav_width:           0
		// Paint the outline directly; layered border/fill siblings cannot supply
		// the background inherited by transparent Win32 row containers.
		transparent:         true
		theme:               workbench_component_theme
		accessibility_label: ui_text('软件更新')
		group_variant:       .outline
		pages:               [ui.SettingPage{
			id:          'updates'
			title:       ui_text('软件更新')
			description: ui_text('当前版本') + ' · Workbench ' + desktop_version
			groups:      [ui.SettingGroup{ items: rows }, ui.SettingGroup{ items: runtime_rows }]
		}]
	}
}

fn (mut app Workshop) handle_desktop_update_event(event string) bool {
	if !app.desktop_update_open { return false }
	if event == 'desktop_update_back' {
		app.desktop_update_open = false
		ui.refresh()
		return true
	}
	if step := ui.settings_update(app.update_settings_config(), event, ui.SettingsInput{ text: ui.text }) {
		app.desktop_update_settings = step.state
		match step.action {
			'general.check_now' { app.start_desktop_update_check() }
			'general.download' {
				app.start_workbench_update(desktop_update_install_target())
			}
			'general.runtime_update' {
				result := app.desktop_update_result
				if result.runtime.tag != '' && app.runtime_info.ready && result.runtime_current == app.runtime_info.version {
					if !app.desktop_update_busy && app.can_start_local_runtime_download() {
						app.desktop_runtime_requested = true
						app.start_local_runtime_download(result.runtime.tag)
					}
				} else if !app.desktop_update_busy && !app.runtime_busy {
					app.desktop_update_open = false
					app.runtime_server_id = ''
					handle_event('runtime')
				}
			}
			'general.open_release' {
				if app.desktop_update_result.update.url != '' {
					host.open_local(app.desktop_update_result.update.url) or {
						ui_alert('无法打开 GitHub', err.msg())
					}
				}
			}
			else {}
		}
		ui.refresh()
		if step.scroll { ui.scroll_to_offset(step.scroll_id, step.scroll_to) }
		if step.focus != '' { ui.focus(step.focus) }
		return true
	}
	return false
}
