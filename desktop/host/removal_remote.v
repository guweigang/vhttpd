module host

import admin_state_store
import encoding.base64
import json2 as json
import time

fn (mut m RemoteManager) removal_restart() ! {
	m.configuration_restart('')!
}

fn (mut m RemoteManager) configuration_restart(expected_revision string) ! {
	instance := shared_config_instance(m)!
	if expected_revision != '' && instance.disk_revision != expected_revision {
		return error('重启前整项目配置已变化，未重启。')
	}
	m.snapshot = RemoteSnapshot{ profile_id: m.profile.id, connected: true, instance: instance }
	m.restart()!
	deadline := time.ticks() + 95000
	for time.ticks() < deadline {
		m.next_probe = 0
		m.tick()
		live := m.snapshot.instance
		if live.boot_id != instance.boot_id && live.ready && live.disk_revision != '' && live.disk_revision == live.effective_revision && m.snapshot.config_status.state == .effective {
			return
		}
		if live.boot_id != instance.boot_id && live.startup_failed() { break }
		time.sleep(200 * time.millisecond)
	}
	return error('重启后整项目生效检查未通过。')
}

fn removal_prepare(m &RemoteManager, root string, changes []admin_state_store.ConfigFileChange, id string) ! {
	shared_config_request(m, .post, '/admin/config/changesets?id=' + id, json.encode(SharedConfigDraft{ config_path: root, files: changes }))!
	shared_config_request(m, .post, '/admin/config/changesets/' + id + '/validate', '') or { return error('整项目校验失败，可能仍有路由或绑定依赖此应用；原配置未发布。') }
}

fn removal_publish(m &RemoteManager, root string, changes []admin_state_store.ConfigFileChange, id string) ! {
	removal_prepare(m, root, changes, id)!
	shared_config_request(m, .post, '/admin/config/changesets/' + id + '/publish', '')!
}

fn (mut s ServerSession) uninstall_application(command ServerCommand) ! {
	s.inspect()!
	if s.state.upgrades.any(!it.finished()) || s.state.deployments.any(!it.finished()) {
		return error('请等待升级或部署完成。')
	}
	profile := s.lifecycle_profile(command.project_id)!
	mut manager := &RemoteManager{}
	manager.connect_with_session(profile, '', s.state.control_path)!
	defer {
		manager.disconnect()
		for endpoint in manager.browser_endpoints {
			mut server := endpoint.server
			server.stop()
		}
	}
	instance := shared_config_instance(manager)!
	if !instance.ready || instance.disk_revision == '' || instance.disk_revision != instance.effective_revision {
		return error('请先让当前配置全部生效，再卸载应用。')
	}
	apps := json.decode[ApplicationsResponse](shared_config_request(manager, .get, '/admin/apps', '')!)!
	matches := apps.apps.filter(it.id == command.name && it.identity.installation_id == command.target_installation_id && it.identity_error == '')
	if matches.len != 1 { return error('应用身份已变化，请刷新后重试。') }
	workspace := shared_config_workspace(manager, profile.config_path)!
	mut sources := map[string]string{}
	for file in workspace.files { sources[file.source.path] = file.value }
	changes := uninstall_changes(profile.config_path, sources, matches[0].identity)!
	id := 'desktop-uninstall-' + new_remote_id()!
	// The Admin changeset persists originals and validates/publishes all files atomically.
	removal_prepare(manager, profile.config_path, changes, id)!
	shared_config_request(manager, .post, '/admin/config/changesets/' + id + '/publish', '') or {
		// A dropped publish response is ambiguous. Reconcile instead of blind retry.
		now := shared_config_workspace(manager, profile.config_path) or { return error('卸载发布结果待确认，请重连检查配置；恢复记录：' + id) }
		for change in changes {
			if !now.files.any(it.source.path == change.path && it.value == change.value) {
				return error('卸载发布未完成，请在 Admin UI 检查变更记录：' + id)
			}
		}
	}
	manager.removal_restart() or {
		mut restore := []admin_state_store.ConfigFileChange{}
		for change in changes {
			restore << admin_state_store.ConfigFileChange{ path: change.path, original: change.value, value: change.original }
		}
		removal_publish(manager, profile.config_path, restore, id + '-restore') or { return error('卸载未生效，自动恢复未完成。请在 Admin UI 恢复变更记录：' + id) }
		manager.removal_restart() or { return error('原配置已恢复，但重启仍失败，请检查远端日志。恢复记录：' + id) }
		return error('卸载后生效检查失败，已恢复原配置并重新启动。')
	}
	s.state = ServerSnapshot{ ...s.state, message: '应用已卸载，整项目配置已生效；源码、数据和日志保留，Admin UI 变更记录可恢复：' + id }
}

fn remote_environment_removal_failure(code string) string {
	return match code {
		'graceful_stop_pending_check_instance_status' { '运行环境未在 15 秒内停止，原目录未归档。' }
		'process_changed_since_preflight', 'foreign_process_in_instance', 'multiple_instance_processes' { '运行进程与运行环境登记不一致，已停止移除。请刷新并核对进程。' }
		'instance_operation_locked' { '运行环境目录已被其他操作锁定，未归档。' }
		'safe_stop_requires_linux_pidfd' { '远端系统缺少安全停止进程所需的 pidfd 支持，未归档。' }
		'unsafe_instances_root', 'unsafe_managed_instance', 'managed_instance_identity_changed', 'unsafe_runtime_binary', 'invalid_instance_name' { '运行环境目录、身份或运行包未通过安全校验，未归档。' }
		'unsafe_archive_root' { '远端归档目录未通过安全校验，原目录未归档。' }
		else { '运行环境移除结果未确认，请刷新服务器状态并检查原目录与归档目录。' }
	}
}

fn (mut s ServerSession) remove_environment(command ServerCommand) ! {
	s.inspect()!
	if s.state.upgrades.any(!it.finished()) || s.state.deployments.any(!it.finished()) {
		return error('请等待升级或部署完成。')
	}
	p := s.lifecycle_profile(command.project_id)!
	runtime := select_remote_runtime(s.state.runtimes, p.runtime_id)!
	body := json.encode({
		'action':     'archive'
		'name':       p.name
		'id':         p.id
		'runtime_id': p.runtime_id
		'binary':     runtime.path + '/vhttpd'
	})
	script := $embed_file('remote_scripts/instance_lifecycle.py').to_string()
	raw := s.shell('printf %s ' + shell_quote(base64.encode_str(body)) + ' | base64 -d | python3 -c ' + shell_quote(script), 30000) or {
		return error(remote_environment_removal_failure(err.msg()))
	}
	result := json.decode[map[string]json.Any](raw)!
	archive := (result['archive'] or { json.Any('') }).str()
	if archive == '' { return error('未确认归档位置，请刷新服务器状态。') }
	profiles := load_remote_profiles()!
	save_remote_profiles(profiles.filter(!(it.server_id == s.server.id && it.id == p.id)))!
	s.inspect()!
	s.state = ServerSnapshot{ ...s.state, message: '远端运行环境已停止并归档，配置、应用和数据保留：' + archive }
}
