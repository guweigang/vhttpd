module host

import json2 as json
import time

fn (mut m Manager) default_takeover_control(shared &DefaultRelay, action string, selection TakeoverSelection, body string) !TakeoverStatus {
	mut relay := shared
	admin := m.info.admin_url.all_before('/admin/ui/')
	if !admin.starts_with('http://127.0.0.1:') && !admin.starts_with('http://localhost:') && !admin.starts_with('http://[::1]:') {
		return error('default_takeover_requires_loopback_admin')
	}
	if !relay.alive() || relay.state() != 'registered' {
		m.takeover_status = TakeoverStatus{}
		return error('default_relay_not_registered')
	}
	if action == 'start' {
		relay.set_receiver(RelayReceiver{ admin: admin, token: m.token, selection: selection, expires_ms: time.now().unix_milli() + 900000 })!
	}
	response := relay.admin_request(.post, '/admin/runtime/takeover', body) or {
		// Reconcile the remote lease before changing a receiver after a lost reply.
		return error('default_takeover_status_unconfirmed')
	}
	if response.status_code != 200 {
		return error('default_takeover_status_unconfirmed')
	}
	mut status := json.decode[TakeoverStatus](response.body)!
	relay.mu.@lock()
	in_flight := relay.in_flight
	relay.mu.unlock()
	status = TakeoverStatus{ ...status, local_in_flight: in_flight }
	if status.binding_protocol != 2 { return error('application_binding_protocol_unsupported') }
	if !status.active && in_flight == 0 {
		relay.clear_receiver(admin)
	} else if action == 'start' && status.expires_ms > 0 {
		relay.set_receiver(RelayReceiver{ admin: admin, token: m.token, selection: selection, expires_ms: status.expires_ms })!
	}
	return status
}

fn (mut r DefaultRelay) clear_receiver(admin string) {
	r.mu.@lock()
	defer { r.mu.unlock() }
	if r.receiver.admin == admin { r.receiver = RelayReceiver{} }
}

fn (mut m Manager) select_default_relay_for_takeover(shared &DefaultRelay, binding ApplicationBinding) ! {
	if !shared.alive() || shared.state() != 'registered' {
		return error('本机 Relay 尚未连接。')
	}
	if binding.environment_id != shared.binding.target_id {
		return error('当前应用的远端安装不在本机 Relay 绑定的 Hub 上。')
	}
	m.default_takeover_relay = shared
	m.takeover_next_probe = time.ticks() + 5000
}

fn (mut m Manager) clear_default_takeover_receiver() {
	if !isnil(m.default_takeover_relay) {
		mut relay := m.default_takeover_relay
		relay.clear_receiver(m.info.admin_url.all_before('/admin/ui/'))
	}
	m.default_takeover_relay = unsafe { nil }
}

fn (m &Manager) require_desktop_takeover_receiver() ! {
	body := workspace_get(m.info.admin_url.all_before('/admin/ui/'), m.token,
		'/admin/runtime/takeover/receiver') or { return error('请先为本机运行环境选择支持共享 Relay 接管的新版运行包。') }
	if body != '{"desktop_receiver":true}' { return error('desktop_takeover_receiver_unsupported') }
}
