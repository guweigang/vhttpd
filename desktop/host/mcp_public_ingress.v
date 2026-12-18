module host

import net.urllib
import runtime_plan

pub struct McpPublicIngress {
pub:
	mcp_origin string
	relay_origin string
	error string
}

fn (mut s ServerSession) inspect_mcp_public_ingress(command ServerCommand) !McpPublicIngress {
	mut manager, endpoint := s.ordinary_remote(command.project_id) or { return error('无法连接绑定环境的管理端，请检查远端主机连接。') }
	defer { ordinary_close(mut manager) }
	instance := ordinary_instance(endpoint) or { return error('请启动绑定的远端环境，并确认配置已生效。') }
	workspace := ordinary_workspace(endpoint) or { return error('无法读取绑定环境的配置。') }
	if ordinary_source_revision(workspace) != instance.effective_revision {
		return error('远端配置已变化，请刷新回源信息。')
	}
	plan := ordinary_runtime_plan(workspace) or { return error('无法解析绑定环境的配置。') }
	return mcp_public_ingress(plan, command.shared_relay)
}

fn mcp_public_ingress(plan runtime_plan.RuntimePlan, connection SharedRelay) !McpPublicIngress {
	carrier := urllib.parse(connection.url)!
	hub := plan.relays[connection.relay_id] or { return error('远端环境中找不到绑定的 Relay ID。') }
	if hub.mode != 'hub' || hub.carrier != 'websocket' || hub.options.strings['path'] != carrier.path
		|| connection.token == '' || connection.token != hub.options.strings['token'] {
		return error('远端 Hub 的模式、路径或认证与本机绑定不符。')
	}
	ref := hub.ingress or { return error('远端 Relay Hub 没有关联监听器。') }
	listener := plan.listeners[ref.id] or { return error('远端 Relay Hub 没有关联监听器。') }
	mut origins := []string{}
	for pipeline in plan.pipelines {
		if pipeline.ingress.domain != .listener || pipeline.egress.domain != .adapter
			|| '/mcp' !in pipeline.match.paths { continue }
		adapter := plan.adapters[pipeline.egress.id] or { continue }
		if adapter.kind != 'relay-delivery' || adapter.options.strings['target'] != 'relay:' + connection.relay_id
			|| adapter.options.strings['route'] != 'relay/local-mcp' { continue }
		ingress := plan.listeners[pipeline.ingress.id] or { continue }
		origin := mcp_listener_origin(ingress) + '/mcp'
		if origin !in origins { origins << origin }
	}
	if origins.len != 1 { return error('当前 Hub 需要一个明确转发到它的 /mcp HTTP 入口。') }
	return McpPublicIngress{ mcp_origin: origins[0], relay_origin: mcp_listener_origin(listener) + carrier.path }
}

fn mcp_listener_origin(listener runtime_plan.ListenerPlan) string {
	address := match listener.host {
		'', '0.0.0.0' { '127.0.0.1' }
		'::' { '::1' }
		else { listener.host }
	}
	scheme := if listener.tls.enabled { 'https' } else { 'http' }
	return scheme + '://' + url_host(address) + ':' + listener.port.str()
}
