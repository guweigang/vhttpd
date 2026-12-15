module devmcp

import host
import json2 as json
import time

fn (s &Service) queue_takeover(call RelayCall, worker host.Worker, inventory ManagementTargets, approve fn (string) bool) ! {
	s.check_management_binding(call)!
	a := call.args
	profiles := inventory.profiles.filter(it.id == a.target_id && it.server_id != '' && it.config_path != '')
	if profiles.len != 1 { return error('unknown_target: call targets_list') }
	action := call.tool.all_after('takeover_')
	if action == 'start' {
		local := if isnil(s.global) {
			host.McpTakeoverSnapshot{ preview: inventory.local.mcp_takeover_preview, active: inventory.local.takeover_status.active }
		} else {
			request := host.DevelopmentCall{ tool: '_takeover_snapshot', access: s.management_access(call) }
			select {
				worker.development <- request {}
				else { return error('Workbench runtime worker busy') }
			}
			result := <-request.reply
			if result.error { return error(result.value) }
			json.decode[host.McpTakeoverSnapshot](result.value)!
		}
		p := local.preview
		if p.plan_id == '' || p.plan_id != a.plan_id || p.target_id != a.target_id {
			return error('invalid_takeover_plan: prepare again')
		}
		if p.expires_at <= time.now().unix() && !local.active {
			return error('stale_takeover_plan: prepare again')
		}
		if !approve('开启本地流量接管 → ${profiles[0].name} / ${p.component}\n开放平台应用：${p.open_app_id}\n账号：${p.account}\n经 Relay ${p.relay_id} 发送到本机，租约最长 15 分钟。') {
			return error('takeover_denied')
		}
		s.check_management_binding(call)!
	}
	select {
		worker.mcp_takeover <- host.McpTakeoverRequest{
			action:          action
			default_relay:   if !isnil(s.default_relay) && s.default_relay.binding.target_id == profiles[0].id { s.default_relay } else { unsafe { nil } }
			target:          profiles[0]
			installation_id: a.installation_id
			account:         a.account
			plan_id:         a.plan_id
			lease_id:        a.lease_id
			generation:      a.binding_revision
			deadline:        call.deadline
			access:          s.management_access(call)
			reply:           call.reply
		} {
		}
		else {
			return error('Workbench runtime worker busy')
		}
	}
}
