module host

import admin_state_store
import app_bundle
import config
import crypto.rand
import crypto.sha256
import json2 as json
import os
import runtime_plan
import toml

// A dedicated link is scoped to a remote environment, not an application or
// account. Existing debug/control hubs are reused before creating this link.
fn takeover_link_id(binding ApplicationBinding) string {
	return 'desktop_debug_' + sha256.hexhash(binding.server_id + '\n' + binding.config_path)[..16]
}

struct TakeoverHubConfig {
	relay_id string
	token    string
	port     int
	path     string
	changes  []admin_state_store.ConfigFileChange
}

fn takeover_workspace_revision(workspace SharedConfigWorkspace, changes []admin_state_store.ConfigFileChange) string {
	mut entries := []string{}
	for file in workspace.files {
		matches := changes.filter(it.path == file.source.path)
		value := if matches.len == 1 { matches[0].value } else { file.value }
		entries << file.source.path + ':' + sha256.hexhash(value)
	}
	entries.sort()
	return sha256.hexhash(entries.join('\n'))
}

fn takeover_publish(m &RemoteManager, workspace SharedConfigWorkspace, changes []admin_state_store.ConfigFileChange, id string) ! {
	instance := shared_config_instance(m)!
	if !instance.ready || instance.disk_revision != instance.effective_revision || instance.disk_revision != takeover_workspace_revision(workspace, []) {
		return error('整项目配置已变化或尚未生效，未发布自动接管配置。')
	}
	// Include unchanged sources as compare-and-swap guards. The existing Admin
	// writer verifies all originals together under its project publication lock.
	mut guarded := []admin_state_store.ConfigFileChange{}
	for file in workspace.files {
		matches := changes.filter(it.path == file.source.path)
		guarded << if matches.len == 1 {
			matches[0]
		} else {
			admin_state_store.ConfigFileChange{ path: file.source.path, original: file.value, value: file.value }
		}
	}
	removal_publish(m, workspace.config_path, guarded, id)!
}

fn takeover_hub_config(workspace SharedConfigWorkspace, id string, port int, token string, preferred ...string) !TakeoverHubConfig {
	plan := ordinary_runtime_plan(workspace)!
	control_route := if preferred.len == 1 { desktop_takeover_control_route } else { 'debug/control' }
	if pipeline := plan.pipeline(control_route) {
		if pipeline.ingress.domain != .relay || pipeline.egress.domain != .adapter {
			return error('远端 debug/control 已被其他用途占用，未覆盖现有配置。')
		}
		adapter := plan.adapters[pipeline.egress.id] or { return error('远端接管控制出口缺失。') }
		if adapter.kind != 'debug-control' || adapter.options.strings['route'] != 'debug/http' {
			return error('远端 debug/control 与本地接管协议不匹配，未覆盖现有配置。')
		}
		if preferred.len == 1 && pipeline.ingress.id != preferred[0] {
			return error('现有 debug/control 未绑定到本机 Relay，需先审阅远端配置。')
		}
		return takeover_hub_descriptor(plan, pipeline.ingress.id)
	}
	// Prefer an existing authenticated hub. Never rotate its token or expose a
	// new public listener just to enable local debugging.
	mut hubs := []string{}
	for key, relay in plan.relays {
		if relay.mode == 'hub' {
			_ := takeover_hub_descriptor(plan, key) or { continue }
			hubs << key
		}
	}
	hubs.sort()
	if preferred.len == 1 {
		if preferred[0] !in hubs { return error('所选远端 Hub 与本机 Relay 不匹配。') }
		hubs = [preferred[0]]
	}
	mut fragment := ''
	mut hub := TakeoverHubConfig{}
	if hubs.len > 0 {
		hub = takeover_hub_descriptor(plan, hubs[0])!
	} else {
		listener := id + '_ws'
		if id in plan.relays || listener in plan.listeners || port < 1024 || port > 65535 || token.len != 64 {
			return error('自动 Relay 名称或端口冲突，原配置未修改。')
		}
		if plan.listeners.values().any(it.port == port) {
			return error('自动 Relay 端口已被项目使用。')
		}
		hub = TakeoverHubConfig{ relay_id: id, token: token, port: port, path: '/desktop-takeover' }
		fragment = '\n[listeners.${listener}]\nprotocol="websocket"\ntransport="tcp"\nhost="127.0.0.1"\nport=${port}\n\n[relays.${id}]\nmode="hub"\ncarrier="websocket"\nlistener="listener:${listener}"\npath="/desktop-takeover"\nnode_id="${id}-hub"\ntoken=${json.encode(token)}\n'
	}
	adapter := id + if preferred.len == 1 { '_desktop_control' } else { '_control' }
	if adapter in plan.adapters {
		return error('自动接管出口名称已被占用，未覆盖现有配置。')
	}
	fragment += '\n[adapters.${adapter}]\nkind="debug-control"\noptions.route="debug/http"\n\n[[pipelines]]\nid="${control_route}"\ningress="relay:${hub.relay_id}"\negress="adapter:${adapter}"\n'
	roots := workspace.files.filter(it.source.path == workspace.config_path)
	if roots.len != 1 { return error('无法确认远端主配置来源。') }
	value := roots[0].value + fragment
	mut sources := map[string]string{}
	for file in workspace.files {
		sources[file.source.path] = if file.source.path == workspace.config_path {
			value
		} else {
			file.value
		}
	}
	remote_runtime_plan(workspace.config_path, sources)!
	return TakeoverHubConfig{ ...hub, changes: [admin_state_store.ConfigFileChange{ path: workspace.config_path, original: roots[0].value, value: value }] }
}

fn takeover_hub_descriptor(plan runtime_plan.RuntimePlan, id string) !TakeoverHubConfig {
	relay := plan.relays[id] or { return error('远端接管 Relay 不存在。') }
	if relay.mode != 'hub' || relay.carrier != 'websocket' || relay.options.strings['token'] == '' {
		return error('远端接管需要带认证的 WebSocket Hub。')
	}
	ingress := relay.ingress or { return error('远端接管 Hub 缺少监听。') }
	listener := plan.listeners[ingress.id] or { return error('远端接管 Hub 监听不存在。') }
	if listener.tls.enabled || listener.protocol !in ['http', 'websocket'] || listener.host !in [
		'127.0.0.1',
		'0.0.0.0',
		'localhost',
		'',
	] {
		return error('现有接管 Hub 无法通过 SSH 回环转发访问；请保留当前配置并检查监听设置。')
	}
	path := relay.options.strings['path']
	if listener.port <= 0 || !path.starts_with('/') || path.contains('?') || path.contains('#') {
		return error('远端接管 Hub 的地址不完整。')
	}
	return TakeoverHubConfig{ relay_id: id, token: relay.options.strings['token'], port: listener.port, path: path }
}

// Compose the agent and receiver together, including definitions held in
// separate include files. No intermediate invalid project is written.
fn takeover_local_config(root string, relay SharedRelay, engine string) !SharedRelayChangeset {
	plan := config.load_runtime_plan_file(root)!
	if engine !in plan.engines || plan.engines[engine].kind != 'vjsx' {
		return error('所选应用执行器已变化。')
	}
	relay.validate()!
	if relay.token == '' { return error('自动接管 Relay 缺少认证。') }
	mut values := map[string]string{}
	mut originals := map[string]string{}
	for source in config.runtime_config_sources(root)! {
		originals[source.path] = os.read_file(source.path)!
		values[source.path] = originals[source.path]
	}
	if existing := plan.relays[relay.relay_id] {
		if existing.mode != 'agent' || existing.options.strings['token'] != relay.token {
			return error('同名本地 Relay 属于其他连接，未覆盖现有配置。')
		}
		if existing.options.strings['url'] != relay.url || !existing.options.bools['autostart'] {
			mut found := false
			for path, original in originals {
				mut data := toml.parse_text(original)!.to_any().as_map()
				mut items := (data['relays'] or { toml.Any(map[string]toml.Any{}) }).as_map()
				if relay.relay_id !in items { continue }
				if found { return error('Relay 配置来源不唯一。') }
				found = true
				mut item := (items[relay.relay_id] or { return error('Relay 来源已变化。') }).as_map()
				item['url'] = toml.Any(relay.url)
				item['autostart'] = toml.Any(true)
				items[relay.relay_id] = toml.Any(item)
				data['relays'] = toml.Any(items)
				values[path] = app_bundle.encode_config(data)!
			}
			if !found { return error('无法确认本地 Relay 来源。') }
		}
	} else {
		values[root] += shared_relay_toml(relay, relay.relay_id, 'desktop-' + rand.bytes(12)!.hex())!.replace('autostart = false', 'autostart = true')
	}
	if receiver := plan.pipeline('debug/http') {
		if receiver.egress.domain != .adapter {
			return error('debug/http 已被其他用途占用。')
		}
		adapter := plan.adapters[receiver.egress.id] or { return error('接收出口不存在。') }
		if adapter.kind != 'debug-http' {
			return error('debug/http 已被其他用途占用，未覆盖。')
		}
		for path, source in values.clone() {
			mut data := toml.parse_text(source)!.to_any().as_map()
			mut changed := false
			mut adapters := (data['adapters'] or { toml.Any(map[string]toml.Any{}) }).as_map()
			current_engine := adapter.engine or { runtime_plan.ResourceRef{} }
			if receiver.egress.id in adapters && current_engine.str() != 'engine:' + engine {
				mut item := (adapters[receiver.egress.id] or { return error('接收出口已变化。') }).as_map()
				item['engine'] = toml.Any('engine:' + engine)
				adapters[receiver.egress.id] = toml.Any(item)
				data['adapters'] = toml.Any(adapters)
				changed = true
			}
			mut pipelines := (data['pipelines'] or { toml.Any([]toml.Any{}) }).array()
			for i, pipeline in pipelines {
				mut item := pipeline.as_map().clone()
				if (item['id'] or { toml.Any('') }).string() == 'debug/http' && receiver.ingress.str() != 'relay:' + relay.relay_id {
					item['ingress'] = toml.Any('relay:' + relay.relay_id)
					pipelines[i] = toml.Any(item)
					changed = true
				}
			}
			if changed {
				if pipelines.len > 0 { data['pipelines'] = toml.Any(pipelines) }
				values[path] = app_bundle.encode_config(data)!
			}
		}
	} else {
		adapter := 'desktop_debug_receiver'
		if adapter in plan.adapters { return error('自动接收出口名称已被占用。') }
		values[root] += '\n[adapters.${adapter}]\nkind="debug-http"\nengine="engine:${engine}"\n\n[[pipelines]]\nid="debug/http"\ningress="relay:${relay.relay_id}"\negress="adapter:${adapter}"\n'
	}
	mut changes := []SharedRelayFile{}
	mut overrides := map[string]string{}
	for path, value in values {
		if value != originals[path] {
			changes << SharedRelayFile{ path: path, original: originals[path], value: value }
			overrides[path] = value
		}
	}
	config.load_runtime_plan_with_overrides(root, overrides)!
	return SharedRelayChangeset{ config_path: root, files: changes }
}
