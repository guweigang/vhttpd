module host

import admin_state_store
import config
import crypto.sha256
import os
import time

fn (mut m Manager) auto_takeover_start(command Command, progress chan string) ! {
	if command.project.config_path != m.project.config_path || command.takeover.application_id == '' {
		return error('所选应用已变化，请重新打开接管。')
	}
	selection := command.takeover
	if m.database_relay.id != '' { return error('请先关闭当前数据库 Relay。') }
	validate_takeover_application_selection(m.project.config_path, selection)!
	if m.takeover_status.active || m.takeover_status.local_in_flight > 0 || m.phase in [
		.starting,
		.stopping,
	] {
		return error('请先结束当前接管并等待运行环境操作完成。')
	}
	if selection.open_app_id == '' || selection.accounts.len != 1 || selection.accounts[0] == '' || selection.accounts[0].len > 128 {
		return error('绑定应用须配置 open_app_id，并指定一个接管账号。')
	}
	mut t := command.auto_takeover
	if !isnil(command.default_relay) {
		m.select_default_relay_for_takeover(command.default_relay, t.binding)!
		t = AutoTakeoverTarget{ ...t, default_connection: command.default_relay.connection }
	}
	if t.binding.application_identity_mismatch(selection) {
		return error('远端安装目标已变化。')
	}
	resources := takeover_database_resources(m.project.config_path, selection.local_engine_id)!
	m.auto_takeover_progress(progress, '正在检查本地运行环境和应用身份…')
	if isnil(m.process) {
		m.start(m.project, command.binary)!
		m.installation_ready()!
	}
	if !isnil(command.default_relay) { m.require_desktop_takeover_receiver()! }
	m.refresh_config_status()
	if m.config_status.state != .effective {
		return error('本地存在未生效配置，请先发布并检查生效，再开启接管。')
	}
	m.auto_takeover_progress(progress, '正在检查远端 Relay；缺少时自动校验、发布并重启远端运行环境…')
	link := t.request('prepare', '')!
	if isnil(command.default_relay) {
		m.auto_takeover_progress(progress, 'SSH Relay 已准备，正在校验并应用本地接收配置…')
		m.auto_takeover_local(link.relay, selection.local_engine_id, command.binary) or {
			reason := err.msg()
			t.request('restore', link.id) or { return error(reason + '；远端恢复未完成，请重连检查 Admin UI 变更记录：' + link.id) }
			return error(reason + '；本次远端配置已恢复。')
		}
	}
	t.request('commit', link.id) or { return error('两端配置已生效，但服务器连接已断开。请重连后重试；未开启接管。') }
	if resources.len > 0 {
		m.auto_takeover_progress(progress, '正在建立 MySQL Relay 并检查远端数据库连接…')
		m.start_managed_database(command, resources, true)!
	}
	if !isnil(command.default_relay) { m.default_takeover_relay = command.default_relay }
	prepared := TakeoverSelection{ ...selection, relay_id: link.relay.relay_id }
	m.takeover_selection = prepared
	m.auto_takeover_progress(progress, '两端配置已生效，正在确认 Relay 连接和指定账号接管…')
	// Autostart/reconnect is asynchronous. Retry read-only status probes only;
	// never repeat a start request whose response could have been lost.
	deadline := time.ticks() + 15000
	mut connected := false
	for time.ticks() < deadline {
		m.control_takeover('status', prepared) or {
			time.sleep(250 * time.millisecond)
			continue
		}
		connected = true
		break
	}
	if !connected {
		m.close_managed_database(true)!
		return error('接管 Relay 连接尚未确认，请检查本机 Relay 和远端接管路由后重试。')
	}
	if m.takeover_status.active {
		m.close_managed_database(true)!
		return error('此连接已有接管租约，请先确认并结束原接管。')
	}
	m.control_takeover('start', prepared) or {
		// A lost response may still mean an active lease. Reconcile
		// before switching away from the database that lease will use.
		m.control_takeover('status', prepared) or { return error('接管状态待确认，请检查连接。数据库 Relay 仍保持连接。') }
		if m.takeover_status.active { return }
		m.close_managed_database(true)!
		return error('账号接管未开启。')
	}
}

fn (b ApplicationBinding) application_identity_mismatch(s TakeoverSelection) bool {
	return b.app_id != s.application_id || b.installation_id != s.installation_id || b.component != s.component || b.server_id == ''
}

fn (mut m Manager) auto_takeover_progress(progress chan string, message string) {
	m.message = message
	select {
		progress <- message {
		}
		else {
		}
	}
}

fn (mut m Manager) auto_takeover_local(relay SharedRelay, engine string, binary string) ! {
	m.refresh_config_status()
	if m.config_status.state != .effective {
		return error('本地配置尚未生效，未调整 Relay。请先检查整个项目。')
	}
	root := m.project.config_path
	bundle := takeover_local_config(root, relay, engine)!
	m.apply_takeover_local(bundle, binary)!
}

fn (mut m Manager) apply_takeover_local(bundle SharedRelayChangeset, binary string) ! {
	root := bundle.config_path
	if bundle.files.len == 0 { return }
	mut changes := []admin_state_store.ConfigFileChange{}
	for file in bundle.files {
		changes << admin_state_store.ConfigFileChange{ path: file.path, original: file.original, value: file.value }
	}
	// Use exactly the Admin project changeset endpoints, with credentials in
	// headers. The changeset persists the originals for recovery across a crash.
	mut admin := &RemoteManager{ profile: RemoteProfile{ token: m.token }, proxy: &RemoteProxy{ target: m.info.admin_url.all_before('/admin/ui/') } }
	workspace := shared_config_workspace(admin, root)!
	id := 'desktop-takeover-' + new_remote_id()!
	takeover_publish(admin, workspace, changes, id) or {
		now := shared_config_workspace(admin, root) or { return error('本地发布结果待确认，请查看 Admin UI 变更记录：' + id) }
		if takeover_workspace_revision(now, []) != takeover_workspace_revision(workspace, changes) {
			return error('本地配置尚未发布或项目已变化，变更记录：' + id)
		}
	}
	project := m.project
	mut failure := ''
	if shared_config_instance(admin)!.disk_revision != takeover_workspace_revision(workspace, changes) {
		return error('发布后项目发生外部修改，未重启；请查看变更记录：' + id)
	}
	m.installation_stop() or { failure = err.msg() }
	if failure == '' {
		m.start(project, binary) or { failure = err.msg() }
		if failure == '' { m.installation_ready() or { failure = err.msg() } }
	}
	if failure == '' {
		m.refresh_config_status()
		if m.config_status.state != .effective {
			failure = '本地整项目生效检查未通过。'
		}
	}
	if failure == '' { return }
	if !isnil(m.process) {
		m.installation_stop() or { return error('本地未能停止，未覆盖配置；请检查变更记录：' + id) }
	}
	lock_dir := os.join_path(os.dir(root), '.desktop-runtime-lock')
	os.mkdir(lock_dir, mode: 0o700) or { return error('恢复被其他配置操作阻塞，请检查变更记录：' + id) }
	defer { os.rmdir(lock_dir) or {} }
	// Verify every changed source before restoring any of them, and validate
	// the entire original project rather than restarting a partial rollback.
	mut overrides := map[string]string{}
	mut modes := map[string]int{}
	for change in changes {
		if os.is_link(change.path) || os.read_file(change.path)! != change.value {
			return error('配置被外部修改，恢复已停止；变更记录：' + id)
		}
		overrides[change.path] = change.original
		modes[change.path] = int(os.stat(change.path)!.mode & 0o777)
	}
	config.load_runtime_plan_with_overrides(root, overrides)!
	for change in changes {
		component_write(change.path, change.original.bytes(), modes[change.path])!
	}
	mut restored := map[string]string{}
	for source in config.runtime_config_sources(root)! {
		restored[source.path] = os.read_file(source.path)!
	}
	mut entries := []string{}
	for path, value in restored { entries << path + ':' + sha256.hexhash(value) }
	entries.sort()
	if sha256.hexhash(entries.join('\n')) != takeover_workspace_revision(workspace, []) {
		return error('本次改动已恢复，但其他配置发生变化；未自动启动，请先检查整个项目。')
	}
	m.start(project, binary) or { return error('原配置已恢复，本地启动仍失败，请查看日志。') }
	m.installation_ready() or { return error('原配置已恢复，本地仍未就绪，请查看日志。') }
	return error('本地配置启动失败，已恢复原配置并重新启动。')
}

fn (mut m Manager) database_relay_start(command Command, progress chan string) ! {
	selection := command.takeover
	if command.project.config_path != m.project.config_path || command.auto_takeover.binding.application_identity_mismatch(selection) {
		return error('所选应用或远端安装已变化。')
	}
	validate_takeover_application_selection(m.project.config_path, selection)!
	if m.database_relay.id != '' {
		session := m.database_relay
		if !session.ready || session.with_takeover || session.target.binding != command.auto_takeover.binding
			|| command.database_resource_id !in session.resources {
			return error('请先关闭当前数据库连接。')
		}
		m.auto_takeover_progress(progress, '正在验证现有数据库连接…')
		m.probe_managed_database([command.database_resource_id])!
		m.message = '已复用现有数据库连接，查询 SELECT 1 返回 1。'
		return
	}
	if m.takeover_status.active || m.takeover_status.local_in_flight > 0 || m.phase in [.starting, .stopping] {
		return error('请先结束当前 Relay 操作。')
	}
	if command.database_resource_id == '' { return error('请先选择数据库。') }
	resources := takeover_database_resources(m.project.config_path, selection.local_engine_id, command.database_resource_id)!
	if resources.len != 1 { return error('所选数据库未声明为当前执行器的 MySQL 资源。') }
	m.auto_takeover_progress(progress, '正在建立数据库 Relay，远端和本地环境将重启…')
	if isnil(m.process) {
		m.start(m.project, command.binary)!
		m.installation_ready()!
	}
	m.refresh_config_status()
	if m.config_status.state != .effective { return error('请先让本地配置生效。') }
	m.start_managed_database(command, resources, false)!
}

fn (mut m Manager) stop_takeover_and_database(selection TakeoverSelection) ! {
	if m.database_relay.id == '' {
		m.control_takeover('stop', selection)!
		return
	}
	if !m.database_relay.with_takeover || m.database_relay.target.binding.application_identity_mismatch(selection) {
		return error('数据库 Relay 归属其他操作。')
	}
	if !m.takeover_status.known { m.control_takeover('status', selection)! }
	if m.takeover_status.active { m.control_takeover('stop', selection)! }
	deadline := time.ticks() + 12000
	for m.takeover_status.local_in_flight > 0 && time.ticks() < deadline {
		time.sleep(250 * time.millisecond)
		m.control_takeover('status', selection)!
	}
	if m.takeover_status.local_in_flight > 0 {
		return error('本地请求仍在收尾，数据库 Relay 将在处理完毕后关闭。')
	}
	m.close_managed_database(true)!
}
