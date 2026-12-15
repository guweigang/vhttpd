module host

import admin_state_store
import app_bundle
import config
import crypto.sha256
import json2 as json
import os
import relaydb
import time
import toml

struct ManagedDatabaseRelay {
	target          AutoTakeoverTarget
	id              string
	bundle          SharedRelayChangeset
	binary          string
	resources       []string
	ready           bool
	with_takeover   bool
	remote_released bool
}

pub fn takeover_database_resources(root string, engine_id string, selected ...string) ![]string {
	plan := config.load_runtime_plan_file(root)!
	engine := plan.engines[engine_id] or { return error('所选本地执行器已变化。') }
	mut resources := []string{}
	strict := selected.len == 0 || selected[0] != ''
	for reference in engine.resources {
		if selected.len == 1 && selected[0] != '' && reference.id != selected[0] { continue }
		resource := plan.resources[reference.id] or { continue }
		if resource.category != 'db' || resource.kind != 'mysql' { continue }
		if resource.options.strings['relay'] != '' {
			if !strict { continue }
			return error('应用已绑定独立的数据库 Relay，请先恢复直连配置：' + reference.id)
		}
		mut shared := false
		for id, other in plan.engines {
			if id != engine_id && other.resources.any(it == reference) {
				shared = true
				break
			}
		}
		if shared {
			if !strict { continue }
			return error('数据库资源由多个本地执行器共享，未切换绑定：' + reference.id)
		}
		if reference.id !in resources { resources << reference.id }
	}
	resources.sort()
	return resources
}

fn takeover_database_route(id string, index int) string {
	return id + '/db/' + index.str()
}

fn takeover_database_export(workspace SharedConfigWorkspace, app RuntimeApplication, resources []string, id string, port int, token string) !TakeoverHubConfig {
	plan := ordinary_runtime_plan(workspace)!
	listener := id + '_ws'
	if id in plan.relays || listener in plan.listeners || port < 1024 || port > 65535
		|| plan.listeners.values().any(it.port == port) || token.len != 64 {
		return error('数据库 Relay 端口或名称已被占用。')
	}
	root := workspace.files.filter(it.source.path == workspace.config_path)
	if root.len != 1 { return error('无法确认远端主配置来源。') }
	mut value := root[0].value
	value += '\n[listeners.${listener}]\nprotocol="websocket"\ntransport="tcp"\nhost="127.0.0.1"\nport=${port}\n\n[relays.${id}]\nmode="hub"\ncarrier="websocket"\nlistener="listener:${listener}"\npath="/desktop-database"\nnode_id="${id}-hub"\ntoken=${json.encode(token)}\n'
	for i, resource_id in resources {
		resource := plan.resources[resource_id] or { return error('远端缺少同名 MySQL 资源：' + resource_id) }
		if !app.resources.any(it.id == resource_id) || resource.category != 'db' || resource.kind != 'mysql' || resource.options.strings['relay'] != '' {
			return error('所选远端安装没有可导出的直连 MySQL 资源：' + resource_id)
		}
		adapter := id + '_db_' + i.str()
		route := takeover_database_route(id, i)
		if adapter in plan.adapters || plan.pipeline(route) != none {
			return error('数据库 Relay 导出名称冲突。')
		}
		value += '\n[adapters.${adapter}]\nkind="db-resource"\noptions.resource=${json.encode(resource_id)}\noptions.access="read-write"\n\n[[pipelines]]\nid="${route}"\ningress="relay:${id}"\negress="adapter:${adapter}"\n'
	}
	mut sources := map[string]string{}
	for file in workspace.files { sources[file.source.path] = file.value }
	sources[workspace.config_path] = value
	remote_runtime_plan(workspace.config_path, sources)!
	return TakeoverHubConfig{
		relay_id: id
		port:     port
		token:    token
		path:     '/desktop-database'
		changes:  [
			admin_state_store.ConfigFileChange{ path: workspace.config_path, original: root[0].value, value: value },
		]
	}
}

fn takeover_database_client(root string, relay SharedRelay, resources []string) !SharedRelayChangeset {
	plan := config.load_runtime_plan_file(root)!
	if relay.relay_id in plan.relays { return error('本地数据库 Relay 名称已被占用。') }
	mut files := []SharedRelayFile{}
	mut overrides := map[string]string{}
	mut found := map[string]bool{}
	for source in config.runtime_config_sources(root)! {
		original := os.read_file(source.path)!
		mut value := original
		mut data := toml.parse_text(original)!.to_any().as_map()
		mut all_resources := (data['resources'] or { toml.Any(map[string]toml.Any{}) }).as_map()
		mut databases := (all_resources['db'] or { toml.Any(map[string]toml.Any{}) }).as_map()
		mut changed := false
		for i, id in resources {
			name := id.all_after('db/')
			if name !in databases { continue }
			if id in found { return error('数据库资源来源不唯一：' + id) }
			found[id] = true
			databases[name] = toml.Any({
				'kind':    toml.Any('mysql')
				'options': toml.Any({
					'relay':           toml.Any('relay:' + relay.relay_id)
					'route':           toml.Any(takeover_database_route(relay.relay_id, i))
					'remote_resource': toml.Any(id)
				})
			})
			changed = true
		}
		if changed {
			all_resources['db'] = toml.Any(databases)
			data['resources'] = toml.Any(all_resources)
			value = app_bundle.encode_config(data)!
		}
		if source.path == root {
			value += shared_relay_toml(relay, relay.relay_id, relay.relay_id + '-agent')!.replace('autostart = false', 'autostart = true')
		}
		if value == original { continue }
		files << SharedRelayFile{ path: source.path, original: original, value: value }
		overrides[source.path] = value
	}
	if found.len != resources.len { return error('无法确认本地数据库资源来源。') }
	config.load_runtime_plan_with_overrides(root, overrides)!
	return SharedRelayChangeset{ config_path: root, files: files }
}

fn (mut m Manager) start_managed_database(command Command, resources []string, with_takeover bool) ! {
	if resources.len == 0 { return }
	target := command.auto_takeover
	reply := target.request_with_resources('database_prepare', '', resources)!
	m.database_cleanup_attempted = false
	m.database_relay = ManagedDatabaseRelay{ target: target, id: reply.id, binary: command.binary, resources: resources.clone(), with_takeover: with_takeover }
	m.install_managed_database(reply.relay, resources) or {
		reason := err.msg()
		m.close_managed_database(true) or { return error(reason + '；' + err.msg()) }
		return error(reason + '；已回收本次数据库 Relay。')
	}
	m.database_relay = ManagedDatabaseRelay{ ...m.database_relay, ready: true }
	m.message = '数据库已连接，查询 SELECT 1 返回 1。'
}

fn (mut m Manager) install_managed_database(relay SharedRelay, resources []string) ! {
	bundle := takeover_database_client(m.project.config_path, relay, resources)!
	component_write(takeover_database_journal(bundle.config_path), json.encode(bundle).bytes(), 0o600)!
	m.database_relay = ManagedDatabaseRelay{ ...m.database_relay, bundle: bundle }
	m.apply_takeover_local(bundle, m.database_relay.binary)!
	m.probe_managed_database(resources)!
}

fn (m &Manager) probe_managed_database(resources []string) ! {
	mut admin := &RemoteManager{ profile: RemoteProfile{ token: m.token }, proxy: &RemoteProxy{ target: m.info.admin_url.all_before('/admin/ui/') } }
	for resource in resources {
		deadline := time.ticks() + 12000
		mut result := relaydb.ProbeResult{ stage: 'carrier' }
		for time.ticks() < deadline {
			raw := shared_config_request(admin, .post, '/admin/runtime/relay/database/probe', json.encode({
				'resource_id': resource
			}))!
			result = json.decode[relaydb.ProbeResult](raw)!
			if result.ok { break }
			if result.stage != 'carrier' { break }
			time.sleep(250 * time.millisecond)
		}
		if !result.ok {
			stage := match result.stage {
				'carrier', 'transport' { '连接通道' }
				'database' { '远端数据库查询' }
				'response' { '校验查询结果' }
				else { '检查数据库配置' }
			}
			return error('数据库 Relay 失败（' + stage + '）：' + resource)
		}
	}
}

fn restore_takeover_database(bundle SharedRelayChangeset) !bool {
	if bundle.files.len == 0 { return false }
	lock_dir := os.join_path(os.dir(bundle.config_path), '.desktop-runtime-lock')
	os.mkdir(lock_dir, mode: 0o700) or { return error('另一个配置操作正在执行，请重试关闭数据库 Relay。') }
	defer { os.rmdir(lock_dir) or {} }
	mut originals := map[string]string{}
	mut modes := map[string]int{}
	for file in bundle.files {
		if os.is_link(file.path) { return error('本地数据库配置路径已变化。') }
		current := os.read_file(file.path)!
		if current == file.original { continue }
		if current != file.value {
			return error('本地数据库配置已另外编辑，请先在变更记录中恢复。')
		}
		originals[file.path] = file.original
		modes[file.path] = int(os.stat(file.path)!.mode & 0o777)
	}
	if originals.len == 0 { return false }
	config.load_runtime_plan_with_overrides(bundle.config_path, originals)!
	for path, original in originals {
		component_write(path, original.bytes(), modes[path])!
	}
	return true
}

fn (mut m Manager) close_managed_database(restart_local bool) ! {
	session := m.database_relay
	if session.id == '' { return }
	m.database_relay = ManagedDatabaseRelay{ ...session, ready: false }
	mut local_error := ''
	mut restore_local := true
	has_local_overlay := session.bundle.files.len > 0 && os.exists(takeover_database_journal(m.project.config_path))
	if restart_local && !isnil(m.process) && has_local_overlay {
		m.installation_stop() or {
			local_error = err.msg()
			restore_local = false
		}
	}
	if restore_local {
		recover_takeover_database(m.project.config_path) or { local_error = err.msg() }
	}
	// Closing the remote forward also cuts off database access if the local
	// process or either configuration needs manual recovery.
	mut remote_error := ''
	if !session.remote_released {
		if _ := session.target.request('database_release', session.id) {
			m.database_relay = ManagedDatabaseRelay{ ...session, ready: false, remote_released: true }
		} else {
			remote_error = err.msg()
		}
	}
	if local_error != '' { return error(local_error) }
	if remote_error == '' { m.database_relay = ManagedDatabaseRelay{} }
	if restart_local && has_local_overlay && isnil(m.process) {
		m.start(m.project, session.binary)!
		m.installation_ready()!
	}
	if remote_error != '' { return error('数据库 Relay 关闭待确认：' + remote_error) }
	m.message = '数据库 Relay 已关闭，已恢复本地数据库配置。'
}

fn takeover_database_journal(root string) string {
	return os.join_path(workbench_data_dir(), 'database-relays', sha256.hexhash(root) + '.json')
}

fn recover_takeover_database(root string) ! {
	path := takeover_database_journal(root)
	if os.is_link(path) { return error('数据库 Relay 恢复记录路径已变化。') }
	if !os.exists(path) { return }
	bundle := json.decode[SharedRelayChangeset](os.read_file(path)!)!
	if bundle.config_path != root {
		return error('数据库 Relay 恢复记录所属环境已变化。')
	}
	sources := config.runtime_config_sources(root)!
	for file in bundle.files {
		if !sources.any(it.path == file.path) {
			return error('数据库 Relay 恢复来源已变化。')
		}
	}
	restore_takeover_database(bundle)!
	os.rm(path)!
}

fn (mut m Manager) poll_managed_database() {
	if m.database_relay.id == '' || m.database_cleanup_attempted { return }
	stopped := isnil(m.process)
	expired := m.database_relay.with_takeover && m.takeover_status.known && !m.takeover_status.active
		&& m.takeover_status.local_in_flight == 0
	if stopped || expired {
		m.database_cleanup_attempted = true
		m.close_managed_database(!stopped) or { m.message = err.msg() }
	}
}
