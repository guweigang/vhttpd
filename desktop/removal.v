module main

import host

fn (app &Workshop) removal_busy() bool {
	return app.removal_sequence > 0 || app.server_busy || app.server_snapshot.busy || app.runtime_busy || app.snapshot.sequence < app.sequence || app.remote_snapshot.busy || app.deployment_running() || app.remote_upgrade_running()
}

fn (mut app Workshop) removal_command(action string, name string, installation string) {
	if app.removal_busy() { return }
	remote := if action == 'remove_runtime' {
		app.runtime_server_id != ''
	} else {
		app.environment_id != ''
	}
	target := if remote {
		app.remote_id
	} else if app.projects.len > app.selected && app.selected >= 0 {
		app.projects[app.selected].config_path
	} else {
		''
	}
	if remote {
		if !app.server_snapshot.connected || app.server_snapshot.server_id != (if action == 'remove_runtime' {
			app.runtime_server_id
		} else {
			app.environment_id
		}) {
			ui_alert('请先连接服务器', '请在连接与服务器页连接当前目标主机，再重试。')
			return
		}
		next := app.server_sequence + 1
		select {
			app.server_worker.commands <- host.ServerCommand{ sequence: next, action: match action {
				'uninstall_application' { .uninstall_application }
				'remove_environment' { .remove_environment }
				else { .remove_runtime }
			}, server: app.server_snapshot.server, project_id: target, name: name, target_installation_id: installation, runtime_id: name } {
				app.server_sequence = next
				app.server_busy = true
				app.removal_sequence = next
			}
			else {
				ui_alert('操作未提交', '操作队列繁忙，请稍后重试。')
				return
			}
		}
	} else {
		next := app.sequence + 1
		select {
			app.worker.commands <- host.Command{ sequence: next, action: match action {
				'uninstall_application' { .uninstall_application }
				'remove_environment' { .remove_environment }
				else { .remove_runtime }
			}, project: if app.selected >= 0 && app.selected < app.projects.len {
				app.projects[app.selected]
			} else {
				host.Project{}
			}, registry: app.registry, component_id: name, target_installation_id: installation, version_id: name, binary: app.binary } {
				app.sequence = next
				app.removal_sequence = next
			}
			else {
				ui_alert('操作未提交', '操作队列繁忙，请稍后重试。')
				return
			}
		}
	}
	app.removal_remote = remote
	app.removal_action = action
	app.removal_target = target
	app.notice = '正在处理移除操作，等待整项目检查结果…'
	app.remote_message = app.notice
}

fn (mut app Workshop) poll_removal() {
	if app.removal_sequence == 0 { return }
	result := if app.removal_remote {
		app.server_snapshot.component_result
	} else {
		app.snapshot.component_result
	}
	if result.sequence != app.removal_sequence || result.action != app.removal_action { return }
	remote := app.removal_remote
	action := app.removal_action
	target := app.removal_target
	app.removal_sequence = 0
	app.removal_action = ''
	app.notice = ''
	app.remote_message = ''
	if remote && action == 'remove_environment' && result.error {
		// Report inline so the next frame can clear the in-progress state before user input.
		app.remote_message = result.message
		return
	}
	if !result.error {
		if action == 'remove_environment' {
			if remote {
				if app.remote_id == target {
					app.send_remote(.disconnect)
					app.remote_id = ''
					app.show_remote = false
					app.show_servers = true
				}
				app.reload_remote_profiles()
			} else {
				app.projects = host.load_projects(app.registry, []) or { app.projects }
				app.snapshot = host.Snapshot{}
				app.selected = 0
				if app.projects.len > 0 { app.select_current() }
			}
			app.reset_workspace()
		}
		if action == 'uninstall_application' {
			app.workspace_application = ''
			if remote { app.send_remote(.check) }
		}
	}
	app.local_packages = host.installed_local_runtimes() or { []host.InstalledRuntime{} }
	ui_alert(if result.error { '操作未完成' } else { '操作完成' }, result.message)
}

fn (mut app Workshop) handle_removal_event(event string) bool {
	if event == 'runtime' || event == 'runtime_refresh' {
		app.local_packages = host.installed_local_runtimes() or { []host.InstalledRuntime{} }
		return false
	}
	if event == 'workspace_remove_environment' {
		if app.removal_busy() { return true }
		host_name := if app.environment_id == '' {
			host.local_environment_name()
		} else {
			app.environment_name()
		}
		text := host_name + ' / ' + app.workspace_name() + '\n\n' + ui_text(if app.environment_id == '' {
			'停止此环境并移出工作台列表。配置、应用、数据和日志保留在原目录，可通过导入恢复。'
		} else {
			'停止此环境及其中全部应用，并将整个环境归档到远端 removed-environments 目录。配置、应用、数据和日志保留；归档路径将在完成后显示。'
		})
		if ui_confirm_action('移除运行环境', text, '移除', true) {
			app.removal_command('remove_environment', '', '')
		}
		return true
	}
	if event.starts_with('workspace_uninstall_') {
		id := event.all_after('workspace_uninstall_')
		for application in app.workspace_data().applications {
			if application.id != id { continue }
			if app.removal_busy() { return true }
			if application.identity.installation_id == '' || application.identity_error != '' {
				ui_alert('无法安全卸载', '此应用尚无可靠的独立安装身份，请先迁移旧安装身份。')
				return true
			}
			affected := app.workspace_data().applications.filter(it.identity.installation_id == application.identity.installation_id).map(it.id)
			text := (if app.environment_id == '' {
				host.local_environment_name()
			} else {
				app.environment_name()
			}) + ' / ' + app.workspace_name() + '\n\n' + ui_text('影响应用：') + affected.join(', ') + '\n' + ui_text('路由：') + application.pipelines.map(it.id).join(', ') + '\n\n' + ui_text('解除此安装的全部 include 绑定；源码、数据和日志保留在原目录。整项目校验通过后发布；运行中的环境会短暂重启全部应用。生效检查失败时恢复原配置。')
			if ui_confirm_action('卸载应用', text, '卸载', true) {
				app.removal_command('uninstall_application', id, application.identity.installation_id)
			}
		}
		return true
	}
	if event.starts_with('remove_local_runtime_') || event.starts_with('remove_remote_runtime_') {
		if app.removal_busy() { return true }
		remote := event.starts_with('remove_remote_runtime_')
		id := if remote {
			event.all_after('remove_remote_runtime_')
		} else {
			event.all_after('remove_local_runtime_')
		}
		if remote != (app.runtime_server_id != '') { return true }
		if ui_confirm_action('移除运行包', (if remote {
			ui_text('远端 · ') + app.server_snapshot.server.name
		} else {
			host.local_environment_name()
		}) + '\n' + id + '\n\n' + ui_text('仅移除未被使用的版本，并归档保留。默认版本、运行环境或进程仍使用的版本会被阻止移除。'), '移除', true) {
			app.removal_command('remove_runtime', id, '')
		}
		return true
	}
	return false
}
