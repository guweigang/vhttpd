module host

import admin_state_store
import config
import crypto.rand
import json2 as json
import net
import os

fn shared_relay_attach_change(workspace SharedConfigWorkspace, relay SharedRelay) !admin_state_store.ConfigFileChange {
	relay.validate()!
	plan := ordinary_runtime_plan(workspace)!
	if plan.source.schema_version != 2 || !relay.is_native() {
		return error('此运行环境只支持添加 version = 2 配置中的原生 Relay。')
	}
	if existing := plan.relays[relay.relay_id] {
		if existing.mode == 'agent' && existing.carrier == 'websocket'
			&& existing.options.strings['url'] == relay.url
			&& existing.options.strings['token'] == relay.token
			&& existing.options.bools['autostart'] {
			return admin_state_store.ConfigFileChange{}
		}
		return error('运行环境已存在同名 Relay，请在 Admin UI 检查现有配置。')
	}
	roots := workspace.files.filter(it.source.path == workspace.config_path)
	if roots.len != 1 { return error('无法确认运行环境的主配置。') }
	value := roots[0].value + shared_relay_agent_toml(relay, relay.relay_id, 'agent-' + rand.bytes(12)!.hex(), true)!
	return admin_state_store.ConfigFileChange{ path: workspace.config_path, original: roots[0].value, value: value }
}

fn attach_shared_relay_admin(manager &RemoteManager, root string, relay SharedRelay) !bool {
	instance := shared_config_instance(manager)!
	if !instance.ready || instance.config_path != root {
		return error('运行环境尚未就绪或选择已变化，请刷新后重试。')
	}
	workspace := shared_config_workspace(manager, root)!
	change := shared_relay_attach_change(workspace, relay)!
	if change.path == '' { return false }
	id := 'desktop-relay-' + new_remote_id()!
	draft := SharedConfigDraft{ config_path: root, files: [change] }
	shared_config_request(manager, .post, '/admin/config/changesets?id=' + id, json.encode(draft)) or {
		return error('无法创建 Relay 配置变更，请检查管理连接。')
	}
	shared_config_request(manager, .post, '/admin/config/changesets/' + id + '/validate', '') or {
		return error('整项目校验未通过，Relay 配置未发布。')
	}
	shared_config_request(manager, .post, '/admin/config/changesets/' + id + '/publish', '') or {
		current := shared_config_workspace(manager, root) or {
			return error('发布结果待确认，请刷新运行环境后再试。')
		}
		if !current.files.any(it.source.path == change.path && it.value == change.value) {
			return error('Relay 发布未确认，请检查配置是否已被其他操作修改。')
		}
	}
	return true
}

fn (mut m Manager) attach_shared_relay(project Project, relay SharedRelay) !bool {
	root := m.project.config_path
	if root == '' || project != m.project || m.phase in [.starting, .stopping] {
		return error('运行环境已切换或正在启停，请稍后重试。')
	}
	if m.phase == .running {
		admin := &RemoteManager{ profile: RemoteProfile{ token: m.token }, proxy: &RemoteProxy{ target: m.info.admin_url.all_before('/admin/ui/') } }
		added := attach_shared_relay_admin(admin, root, relay)!
		m.refresh_config_status()
		m.workspace_next_probe = 0
		return added
	}
	if !isnil(m.process) { return error('请等待当前运行环境停止。') }
	guard_dir := os.join_path(os.dir(root), '.desktop-runtime-lock')
	os.mkdir(guard_dir, mode: 0o700) or { return error('运行环境正在处理配置，请稍后重试。') }
	defer { os.rmdir(guard_dir) or {} }
	info := inspect_project(project)!
	mut listener := net.listen_tcp(.ip, '${url_host(info.admin_host)}:${info.admin_port}') or {
		return error('管理端口正在使用，请先连接或停止现有运行环境。')
	}
	defer { listener.close() or {} }
	mut files := []SharedConfigSource{}
	for source in config.runtime_config_sources(root)! {
		files << SharedConfigSource{ source: SharedConfigSourcePath{ path: source.path }, value: os.read_file(source.path)! }
	}
	change := shared_relay_attach_change(SharedConfigWorkspace{ config_path: root, files: files }, relay)!
	if change.path == '' { return false }
	mut store := admin_state_store.FileStore.new(info.state_root)!
	store.publish_config_files([change], fn [root, change] () ! {
		config.load_runtime_plan_with_overrides(root, {
			root: change.value
		})!
	}, fn [root] () ! {
		config.load_runtime_plan_file(root)!
	}) or { return error('整项目校验或写入失败，请检查配置和文件权限。') }
	m.configured_workspace = configured_workspace(root)
	m.workspace = m.configured_workspace
	m.configured_next_probe = 0
	m.offline_recovery_status()
	return true
}

pub struct SharedRelayAttachResult {
pub:
	added bool
	error string
}
