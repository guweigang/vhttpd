module main

import host
import net.urllib
import os
import time
import ui

struct DefaultRelayStart {
	relay &host.DefaultRelay = unsafe { nil }
	error string
}

fn default_relay_start(binding host.DefaultRelayBinding, connection host.SharedRelay, binary string, results chan DefaultRelayStart) {
	relay := host.start_default_relay(binding, connection, binary) or {
		results <- DefaultRelayStart{ error: err.msg() }
		return
	}
	results <- DefaultRelayStart{ relay: relay }
}

fn (mut app Workshop) poll_default_relay() {
	if !app.default_relay_loaded {
		app.default_relay_loaded = true
		app.default_relay_binding = host.load_default_relay_binding() or {
			app.default_relay_state = 'invalid'
			return
		}
	}
	select {
		result := <-app.default_relay_results {
			app.default_relay_pending = false
			app.default_relay = result.relay
			app.default_relay_state = if result.error == '' { 'connecting' } else { 'stopped' }
		}
		state := <-app.default_relay_states {
			app.default_relay_refreshing = false
			app.default_relay_state = state
		}
		else {}
	}
	if app.default_relay_binding.target_id == '' || time.ticks() < app.default_relay_check {
		return
	}
	app.default_relay_check = time.ticks() + 3000
	if !isnil(app.default_relay) && app.default_relay.alive() {
		if !app.default_relay_refreshing {
			app.default_relay_refreshing = true
			spawn default_relay_probe(app.default_relay, app.default_relay_states)
		}
		return
	}
	if app.default_relay_refreshing || app.default_relay_pending || app.takeover_auto_sequence > 0 { return }
	if !isnil(app.default_relay) {
		// Keep the gateway alive while the worker finishes a request against it.
		// Existing leases are tied to the old carrier and end on disconnect.
		app.default_relay.close()
		app.default_relay = unsafe { nil }
	}
	binding := app.default_relay_binding
	targets := app.remote_profiles.filter(it.id == binding.target_id)
	if targets.len != 1 || targets[0].server_id == '' {
		app.default_relay_state = 'missing_target'
		return
	}
	items := app.shared_relays.filter(it.id == binding.connection_id)
	if items.len != 1 || !items[0].is_native() || !items[0].url.starts_with('wss://') || items[0].token == '' {
		app.default_relay_state = 'missing_connection'
		return
	}
	app.default_relay_pending = true
	app.default_relay_state = 'connecting'
	// The carrier belongs to Desktop and uses its bundled vhttpd.
	binary := host.workbench_binary(os.executable(), '')
	spawn default_relay_start(binding, items[0], binary, app.default_relay_results)
}

fn default_relay_probe(relay &host.DefaultRelay, states chan string) {
	states <- relay.state()
}

fn (app &Workshop) default_relay_caption() string {
	prefix := ui_text(host.default_relay_name) + ' · '
	return prefix + ui_text(match app.default_relay_state {
		'registered' { '已连接' }
		'disconnected', 'waiting_retry', 'failed', 'reconnecting' { '正在重连' }
		'invalid', 'missing_target', 'missing_connection' { '绑定不可用' }
		else { if app.default_relay_binding.target_id == '' { '待绑定远端 Hub' } else { '正在连接' } }
	})
}

fn (mut app Workshop) bind_default_relay() {
	if !isnil(app.default_relay) || app.default_relay_pending || app.development_ingress_pending { return }
	targets := app.environment_profiles().filter(it.id == app.remote_id)
	eligible := app.shared_relays.filter(it.is_native() && it.url.starts_with('wss://') && it.token != '')
	relays := if app.development_relay_id == '' { eligible } else { eligible.filter(it.id == app.development_relay_id) }
	if targets.len != 1 || targets[0].server_id == '' || relays.len != 1 {
		app.development_message = '请在本机 MCP 设置选择已保存的 Relay 连接，再返回此远端环境绑定。'
		return
	}
	if !ui_confirm_action('绑定本机 Relay', targets[0].name + ' / ' + relays[0].name, '绑定', false) { return }
	binding := host.DefaultRelayBinding{ target_id: targets[0].id, connection_id: relays[0].id }
	host.save_default_relay_binding(binding) or { app.development_message = err.msg(); return }
	app.default_relay_binding = binding
	app.default_relay_check = 0
	app.development_ingress = host.McpPublicIngress{}
}

fn (app &Workshop) default_public_mcp_url() string {
	connection := app.default_relay_connection() or { return '' }
	carrier := urllib.parse(connection.url) or { return '' }
	return 'https://' + carrier.host + '/mcp'
}

fn (app &Workshop) default_relay_connection() ?host.SharedRelay {
	if !isnil(app.default_relay) { return app.default_relay.connection }
	for connection in app.shared_relays {
		if connection.id == app.default_relay_binding.connection_id { return connection }
	}
	return none
}

fn (app &Workshop) default_relay_environment() ?host.RemoteProfile {
	for profile in app.remote_profiles {
		if profile.id == app.default_relay_binding.target_id { return profile }
	}
	return none
}
