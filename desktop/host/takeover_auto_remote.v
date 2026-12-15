module host

import admin_state_store
import app_meta
import os
import net.urllib
import crypto.rand
import json2 as json
import time

pub struct AutoTakeoverTarget {
pub:
	worker  ServerWorker
	server  RemoteServer
	binding ApplicationBinding
	open_app_id string
	default_connection SharedRelay
}

pub struct AutoTakeoverRemoteRequest {
pub:
	action string
	resources []string
	id     string
	target AutoTakeoverTarget
	reply  chan AutoTakeoverRemoteReply = chan AutoTakeoverRemoteReply{cap: 1}
}

pub struct AutoTakeoverRemoteReply {
pub:
	error   bool
	message string
	id      string
	relay   SharedRelay
}

struct AutoTakeoverRemotePlan {
	profile           RemoteProfile
	changes           []admin_state_store.ConfigFileChange
	baseline_revision string
	forward_key string
}

fn matches_takeover_installation(application RuntimeApplication, binding ApplicationBinding) bool {
	// The catalog group ID can differ from the installed component directory.
	return application.identity_error == '' && application.identity.component == binding.component
		&& application.identity.app_id == binding.app_id
		&& application.identity.installation_id == binding.installation_id
}

fn (t AutoTakeoverTarget) request(action string, id string) !AutoTakeoverRemoteReply {
	return t.request_with_resources(action, id, [])
}

fn (t AutoTakeoverTarget) request_with_resources(action string, id string, resources []string) !AutoTakeoverRemoteReply {
	r := AutoTakeoverRemoteRequest{ action: action, id: id, target: t, resources: resources }
	select {
		t.worker.commands <- ServerCommand{ action: .takeover_auto, server: t.server, takeover_auto: r } {
		}
		else {
			return error('服务器正在处理其他操作，请稍后重试。')
		}
	}
	// Includes validation, restart and (on failure) compensation. Never retry a
	// timed-out publication blindly: its outcome may already be committed.
	select {
		value := <-r.reply {
			if value.error { return error(value.message) }
			return value
		}
		240 * time.second {
		}
	}
	return error('自动接管准备结果待确认，请重新连接服务器检查配置；不要重复发布。')
}

fn close_takeover_transport(mut m RemoteManager) {
	m.disconnect()
	for endpoint in m.browser_endpoints {
		mut server := endpoint.server
		server.stop()
	}
}

fn (mut s ServerSession) auto_takeover_remote(r AutoTakeoverRemoteRequest) !AutoTakeoverRemoteReply {
	if !s.state.connected || s.server != r.target.server || !s.session_available() {
		return error('请先连接目标服务器（密码仅本次会话使用），再开启接管；无需配置 Relay。')
	}
	if r.action == 'commit' {
		s.takeover_plans.delete(r.id)
		return AutoTakeoverRemoteReply{}
	}
	if r.action == 'database_release' {
		s.release_takeover_database(r.id)!
		return AutoTakeoverRemoteReply{}
	}
	if r.action == 'restore' {
		pending := s.takeover_plans[r.id] or { return error('Relay 恢复记录已失效，请检查远端 Admin UI 变更记录。') }
		mut manager := &RemoteManager{}
		manager.connect_with_session(pending.profile, '', s.session_reference())!
		defer { close_takeover_transport(mut manager) }
		if pending.changes.len > 0 {
			mut inverse := []admin_state_store.ConfigFileChange{}
			for change in pending.changes {
				inverse << admin_state_store.ConfigFileChange{ path: change.path, original: change.value, value: change.original }
			}
			removal_publish(manager, pending.profile.config_path, inverse, r.id + '-restore')!
			manager.configuration_restart(pending.baseline_revision)!
		}
		s.takeover_plans.delete(r.id)
		return AutoTakeoverRemoteReply{}
	}
	if r.action !in ['prepare', 'database_prepare'] { return error('未知自动接管操作。') }
	if s.takeover_plans.values().any(it.profile.server_id == s.server.id && it.profile.config_path == r.target.binding.config_path) {
		return error('上次 Relay 准备尚未确认，请先检查其配置状态。')
	}
	s.inspect()!
	if s.state.upgrades.any(!it.finished()) || s.state.deployments.any(!it.finished()) {
		return error('请等待远端升级或部署完成。')
	}
	profiles := s.state.projects.filter(it.config_path == r.target.binding.config_path && it.server_id == s.server.id)
	if profiles.len != 1 { return error('远端运行环境已变化，请重新关联应用。') }
	profile := s.lifecycle_profile(profiles[0].id)!
	mut manager := &RemoteManager{}
	manager.connect_with_session(profile, '', s.session_reference())!
	defer { close_takeover_transport(mut manager) }
	instance := shared_config_instance(manager)!
	if !instance.ready || instance.disk_revision == '' || instance.disk_revision != instance.effective_revision {
		return error('远端有未生效配置或启动异常，请先恢复到已生效状态；尚未修改 Relay。')
	}
	apps := json.decode[ApplicationsResponse](shared_config_request(manager, .get, '/admin/apps', '')!)!
	matches := apps.apps.filter(matches_takeover_installation(it, r.target.binding))
	if matches.len == 0 {
		return error('远端应用安装身份已变化，未修改 Relay。')
	}
	if r.target.open_app_id != '' {
		path := os.dir(profile.config_path) + '/apps/' + r.target.binding.component + '/takeover.json'
		raw := s.shell_limited('set -eu\np=' + shell_quote(path) + '\n[ -f "$p" ] && [ ! -L "$p" ] || exit 1\nhead -c 1025 "$p"\n', 5000, 4096) or {
			return error('远端安装缺少可读的 takeover.json，未修改 Relay。')
		}
		deployed := app_meta.parse_open_app_id(raw) or { return error('远端安装的 takeover.json 无效，未修改 Relay。') }
		if deployed != r.target.open_app_id {
			return error('远端安装的开放平台应用标识与绑定上下文不一致，未修改 Relay。')
		}
	}
	workspace := shared_config_workspace(manager, profile.config_path)!
	// The OS chooses a free loopback port; a later bind race fails the restart
	// check and restores the original project, rather than picking a public port.
	port := if r.action == 'database_prepare' || r.target.default_connection.id == '' {
		s.shell("python3 - <<'PY'\nimport socket\ns=socket.socket(); s.bind(('127.0.0.1',0)); print(s.getsockname()[1]); s.close()\nPY\n", 5000)!.trim_space().int()
	} else { 0 }
	database := r.action == 'database_prepare'
	id := (if database { 'desktop-database-' } else { 'desktop-takeover-' }) + new_remote_id()!
	token := rand.bytes(32)!.hex()
	hub := if database {
		if matches.len != 1 || r.resources.len == 0 { return error('无法确认数据库所属的远端安装。') }
		takeover_database_export(workspace, application_with_bindings(matches[0], apps.apps), r.resources,
			'desktop_db_' + rand.bytes(12)!.hex(), port, token)!
	} else if r.target.default_connection.id != '' {
		connection := r.target.default_connection
		hub := takeover_hub_config(workspace, takeover_link_id(r.target.binding), 0, '', connection.relay_id)!
		if hub.path != urllib.parse(connection.url)!.path || hub.token != connection.token { return error('本机 Relay 凭据与目标 Hub 不匹配。') }
		hub
	} else {
		takeover_hub_config(workspace, takeover_link_id(r.target.binding), port, token)!
	}
	if hub.changes.len > 0 {
		takeover_publish(manager, workspace, hub.changes, id) or {
			// Reconcile ambiguous publish responses before deciding to restore.
			now := shared_config_workspace(manager, profile.config_path) or { return error('Relay 发布结果待确认；请检查 Admin UI 变更记录：' + id) }
			if takeover_workspace_revision(now, []) != takeover_workspace_revision(workspace, hub.changes) {
				return error('Relay 发布未完成或项目已变化，请检查变更记录：' + id)
			}
		}
		manager.configuration_restart(takeover_workspace_revision(workspace, hub.changes)) or {
			mut inverse := []admin_state_store.ConfigFileChange{}
			for change in hub.changes {
				inverse << admin_state_store.ConfigFileChange{ path: change.path, original: change.value, value: change.original }
			}
			removal_publish(manager, profile.config_path, inverse, id + '-restore') or { return error('Relay 未生效，恢复需检查变更记录：' + id) }
			manager.configuration_restart(takeover_workspace_revision(workspace, [])) or { return error('原配置已恢复，远端仍未就绪或有其他配置改动，请检查变更记录：' + id) }
			return error('Relay 启动检查失败，远端原配置已恢复并重新启动。')
		}
	}
	if !database && r.target.default_connection.id != '' {
		s.takeover_plans[id] = AutoTakeoverRemotePlan{ profile: profile, changes: hub.changes, baseline_revision: takeover_workspace_revision(workspace, []) }
		return AutoTakeoverRemoteReply{ id: id, relay: r.target.default_connection }
	}
	// Keep this transport alive with the authenticated server session. The
	// local agent uses the SSH forward directly, never the browser proxy.
	key := profile.id + '/' + hub.relay_id
	mut forward := s.takeover_forwards[key] or { &RemoteManager{} }
	if isnil(forward.proxy) || forward.profile.admin_port != hub.port {
		close_takeover_transport(mut forward)
		forward = &RemoteManager{}
		forward.connect_with_session(RemoteProfile{ ...profile, admin_port: hub.port }, '', s.session_reference()) or {
			s.takeover_plans[id] = AutoTakeoverRemotePlan{ profile: profile, changes: hub.changes, baseline_revision: takeover_workspace_revision(workspace, []) }
			s.auto_takeover_remote(AutoTakeoverRemoteRequest{ action: 'restore', id: id, target: r.target }) or { return error('SSH 转发失败，远端恢复未完成；变更记录：' + id) }
			return error('SSH Relay 转发未建立，远端原配置已恢复。')
		}
		s.takeover_forwards[key] = forward
	}
	s.takeover_plans[id] = AutoTakeoverRemotePlan{ profile: profile, changes: hub.changes, baseline_revision: takeover_workspace_revision(workspace, []), forward_key: if database { key } else { '' } }
	return AutoTakeoverRemoteReply{ id: id, relay: SharedRelay{ id: profile.id, name: if database { '数据库 Relay' } else { '自动本地接管' }, relay_id: hub.relay_id, url: forward.proxy.target.replace('http://', 'ws://') + hub.path, token: hub.token } }
}

fn (mut s ServerSession) release_takeover_database(id string) ! {
	pending := s.takeover_plans[id] or { return error('远端回收记录不在此会话，请在 Admin UI 检查变更记录：' + id) }
	if pending.forward_key == '' { return error('此配置不属于临时数据库 Relay。') }
	if mut forward := s.takeover_forwards[pending.forward_key] {
		close_takeover_transport(mut forward)
		s.takeover_forwards.delete(pending.forward_key)
	}
	if pending.profile.server_id != s.server.id { return error('请重新连接数据库 Relay 所在服务器。') }
	mut manager := &RemoteManager{}
	manager.connect_with_session(pending.profile, '', s.session_reference())!
	defer { close_takeover_transport(mut manager) }
	workspace := shared_config_workspace(manager, pending.profile.config_path)!
	mut inverse := []admin_state_store.ConfigFileChange{}
	for change in pending.changes {
		files := workspace.files.filter(it.source.path == change.path)
		if files.len != 1 { return error('数据库 Relay 配置来源已变化：' + id) }
		current := files[0].value
		if current == change.original { continue }
		// The generated configuration is a single appended block. Remove
		// only that block so other configuration edits can survive cleanup.
		fragment := change.value[change.original.len..]
		at := current.index(fragment) or { return error('数据库 Relay 配置已另外编辑，请检查变更记录：' + id) }
		value := current[..at] + current[at + fragment.len..]
		inverse << admin_state_store.ConfigFileChange{path: change.path, original: current, value: value}
	}
	if inverse.len > 0 {
		takeover_publish(manager, workspace, inverse, id + '-release')!
	}
	instance := shared_config_instance(manager)!
	if instance.effective_revision != instance.disk_revision {
		manager.configuration_restart(takeover_workspace_revision(workspace, inverse))!
	}
	s.takeover_plans.delete(id)
}
