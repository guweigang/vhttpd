module host

import app_bundle
import config
import os
import time

fn test_auto_takeover_matches_installation_when_catalog_group_differs() {
	binding := ApplicationBinding{app_id: 'app-uuid', installation_id: 'install-uuid', component: 'bodytest'}
	identity := app_bundle.ApplicationIdentity{app_id: binding.app_id, installation_id: binding.installation_id, component: binding.component}
	application := RuntimeApplication{id: 'wechat', identity: identity}
	assert matches_takeover_installation(application, binding)
	assert !matches_takeover_installation(application, ApplicationBinding{...binding, installation_id: 'other-install'})
	assert !matches_takeover_installation(application, ApplicationBinding{...binding, app_id: 'other-app'})
	assert !matches_takeover_installation(application, ApplicationBinding{...binding, component: 'wechat'})
	assert !matches_takeover_installation(RuntimeApplication{...application, identity_error: 'application_binding_ambiguous'}, binding)
}

fn auto_fixture_workspace(root string, sources map[string]string) SharedConfigWorkspace {
	mut files := []SharedConfigSource{}
	for path, value in sources {
		files << SharedConfigSource{ source: SharedConfigSourcePath{ path: path }, value: value }
	}
	return SharedConfigWorkspace{ config_path: root, files: files }
}

fn test_auto_takeover_creates_private_hub_and_reuses_included_authenticated_hub() ! {
	root := '/remote/vhttpd.toml'
	workspace := auto_fixture_workspace(root, {
		root: 'version=2\n'
	})
	created := takeover_hub_config(workspace, 'desktop_debug_test', 24321, 'ab'.repeat(32))!
	assert created.changes.len == 1
	assert created.token == 'ab'.repeat(32)
	assert created.changes[0].value.contains('host="127.0.0.1"')
	assert !created.changes[0].value.contains('0.0.0.0')
	installed := auto_fixture_workspace(root, {
		root: created.changes[0].value
	})
	again := takeover_hub_config(installed, 'unused_id', 24322, 'cd'.repeat(32))!
	assert again.changes.len == 0
	assert again.relay_id == created.relay_id && again.token == created.token && again.port == created.port
	// Hub and control route are deliberately in different include sources.
	main := 'version=2\ninclude=["hub.toml","control.toml"]\n'
	hub := '[listeners.ws]\nprotocol="websocket"\nhost="127.0.0.1"\nport=23456\n[relays.database]\nmode="hub"\ncarrier="websocket"\nlistener="listener:ws"\npath="/relay"\ntoken="kept-secret"\n'
	control := '[adapters.control]\nkind="debug-control"\noptions.route="debug/http"\n[[pipelines]]\nid="debug/control"\ningress="relay:database"\negress="adapter:control"\n'
	separate := auto_fixture_workspace(root, {
		root:                   main
		'/remote/hub.toml':     hub
		'/remote/control.toml': control
	})
	reused := takeover_hub_config(separate, 'unused_id', 24322, 'cd'.repeat(32))!
	assert reused.changes.len == 0 && reused.relay_id == 'database' && reused.token == 'kept-secret'
	missing_control := auto_fixture_workspace(root, {
		root:               'version=2\ninclude=["hub.toml"]\n'
		'/remote/hub.toml': hub
	})
	completed := takeover_hub_config(missing_control, 'desktop_debug_test', 24322, 'cd'.repeat(32))!
	assert completed.relay_id == 'database' && completed.token == 'kept-secret'
	assert completed.changes.len == 1 && completed.changes[0].path == root
	assert !completed.changes[0].value.contains('[listeners.')
	assert separate.files.filter(it.source.path == '/remote/hub.toml')[0].value == hub
}

fn test_auto_takeover_does_not_overwrite_unrelated_control_pipeline() ! {
	root := '/remote/vhttpd.toml'
	source := 'version=2\n[listeners.web]\nprotocol="http"\nhost="127.0.0.1"\nport=23456\n[adapters.reply]\nkind="fixed-response"\noptions.body="kept"\n[[pipelines]]\nid="debug/control"\ningress="listener:web"\negress="adapter:reply"\n'
	takeover_hub_config(auto_fixture_workspace(root, {
		root: source
	}), 'desktop_debug_test', 24321, 'ab'.repeat(32)) or {
		assert err.msg().contains('未覆盖')
		return
	}
	assert false, 'An unrelated control pipeline was overwritten'
}

fn test_auto_takeover_agent_receiver_cross_include_reuse_and_switch() ! {
	dir := os.join_path(os.real_path(os.temp_dir()), 'auto-takeover-${os.getpid()}-${time.sys_mono_now()}')
	os.mkdir_all(dir)!
	defer { os.rmdir_all(dir) or {} }
	root := dir + '/vhttpd.toml'
	os.write_file(root, 'version=2\ninclude=["relay.toml","receiver.toml","routes.toml"]\n[engines.alpha]\nkind="vjsx"\nentry="alpha.mts"\n[engines.beta]\nkind="vjsx"\nentry="beta.mts"\n[resources.db.app]\nkind="mysql"\noptions.relay="relay:database"\noptions.route="db/app"\noptions.remote_resource="db/app"\n')!
	os.write_file(dir + '/relay.toml', '[relays.database]\nmode="agent"\ncarrier="websocket"\nurl="ws://127.0.0.1:12345/relay"\ntoken="kept-secret"\nautostart=true\n')!
	os.write_file(dir + '/receiver.toml', '[adapters.debug]\nkind="debug-http"\nengine="engine:alpha"\n')!
	os.write_file(dir + '/routes.toml', '[[pipelines]]\nid="debug/http"\ningress="relay:database"\negress="adapter:debug"\n')!
	relay := SharedRelay{ id: 'ab'.repeat(12), name: 'fixture', relay_id: 'database', token: 'kept-secret', url: 'ws://127.0.0.1:12345/relay' }
	unchanged := takeover_local_config(root, relay, 'alpha')!
	assert unchanged.files.len == 0
	changed := takeover_local_config(root, SharedRelay{ ...relay, url: 'ws://127.0.0.1:12346/relay' }, 'beta')!
	assert changed.files.len == 2
	assert changed.files.any(it.path == dir + '/relay.toml')
	assert changed.files.any(it.path == dir + '/receiver.toml')
	mut overrides := map[string]string{}
	for file in changed.files { overrides[file.path] = file.value }
	plan := config.load_runtime_plan_with_overrides(root, overrides)!
	assert plan.adapters['debug'].engine?.id == 'beta'
	assert plan.resources['db/app'].options.strings['relay'] == 'relay:database'
	assert plan.relays['database'].options.strings['token'] == 'kept-secret'
	assert config.load_runtime_plan_file(root)!.adapters['debug'].engine?.id == 'alpha'
	// Token mismatch is a different connection, never an automatic overwrite.
	takeover_local_config(root, SharedRelay{ ...relay, token: 'other-secret' }, 'alpha') or {
		assert err.msg().contains('未覆盖')
		return
	}
	assert false, 'A different relay connection was overwritten'
}

fn test_auto_takeover_adds_agent_and_receiver_in_one_valid_candidate() ! {
	dir := os.join_path(os.real_path(os.temp_dir()), 'auto-takeover-new-${os.getpid()}-${time.sys_mono_now()}')
	os.mkdir_all(dir)!
	defer { os.rmdir_all(dir) or {} }
	root := dir + '/vhttpd.toml'
	os.write_file(root, 'version=2\n[engines.app]\nkind="vjsx"\nentry="app.mts"\n')!
	relay := SharedRelay{ id: 'ab'.repeat(12), name: 'fixture', relay_id: 'desktop_test', token: 'fixture-token', url: 'ws://127.0.0.1:23456/relay' }
	created := takeover_local_config(root, relay, 'app')!
	assert created.files.len == 1
	os.write_file(root, created.files[0].value)!
	assert takeover_local_config(root, relay, 'app')!.files.len == 0
 other := dir + '/other.toml'
 os.write_file(other, 'version=2\n[engines.app]\nkind="vjsx"\nentry="app.mts"\n')!
 second := takeover_local_config(other,relay,'app')!
 first_plan := config.load_runtime_plan_file(root)!
 second_plan := config.load_runtime_plan_with_overrides(other,{other:second.files[0].value})!
 assert first_plan.relays[relay.relay_id].options.strings['node_id'] != second_plan.relays[relay.relay_id].options.strings['node_id']
}

fn test_default_takeover_reuses_mcp_hub_without_displacing_database_route() ! {
	root := '/remote/vhttpd.toml'
	source := 'version=2
[listeners.web]
protocol="http"
host="127.0.0.1"
port=58595
[relays.edge]
mode="hub"
carrier="websocket"
listener="listener:web"
path="/vhttpd/relay/desktop-mcp"
token="fixture-mcp"
[relays.database]
mode="hub"
carrier="websocket"
listener="listener:web"
path="/database"
token="fixture-database"
[adapters.old_control]
kind="debug-control"
options.route="debug/http"
[[pipelines]]
id="debug/control"
ingress="relay:database"
egress="adapter:old_control"
'
	workspace := auto_fixture_workspace(root, {root: source})
	hub := takeover_hub_config(workspace, 'desktop_debug_test', 0, '', 'edge')!
	assert hub.relay_id == 'edge'
	assert hub.port == 58595
	assert hub.changes.len == 1
	updated := hub.changes[0].value
	assert updated.starts_with(source)
	assert updated.contains('id="desktop/debug-control"\ningress="relay:edge"')
	assert !updated.contains('[listeners.desktop_debug_test')
	verified := takeover_hub_config(auto_fixture_workspace(root, {root:updated}), 'desktop_debug_test', 0, '', 'edge')!
	assert verified.changes.len == 0
}
