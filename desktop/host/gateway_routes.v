module host

import os
import config
import toml
import json2 as json

pub struct GatewayRoute {
pub mut:
	domain   string
	path     string = '/'
	target   string
	external bool
}

pub const gateway_welcome_target = 'builtin:welcome'

const gateway_marker = '\n# Workbench gateway routes v1\n'

fn gateway_rules(name string, zone string, port int, redirect int, input []GatewayRoute) !string {
	return render_gateway_rules(name, zone, port, redirect, input, false)
}

fn render_gateway_rules(name string, zone string, port int, redirect int, input []GatewayRoute, legacy bool) !string {
	effective_input := if input.len == 0 {
		[GatewayRoute{ domain: zone, path: '/', target: gateway_welcome_target }]
	} else {
		input
	}
	mut routes := []GatewayRoute{}
	mut seen := map[string]bool{}
	for item in effective_input {
		domain := item.domain.trim_space().to_lower()
		sub := domain.all_before_last('.' + zone)
		if domain != zone && (!domain.ends_with('.' + zone) || sub.len == 0 || sub.len > 63
			|| domain.len > 253 || sub.starts_with('-') || sub.ends_with('-')
			|| !sub.bytes().all(it.is_alnum() || it == 45)) {
			return error('路由域名须为根域名或其一级子域名。')
		}
		path := item.path.trim_space().trim_right('/')
		if !item.path.trim_space().starts_with('/') || item.path.contains('//') || path.split('/').any(it in [
			'.',
			'..',
		])
			|| !path.bytes().all(it.is_alnum() || it in [45, 46, 47, 95, 126]) {
			return error('路径前缀须以 / 开头，仅支持字母、数字和 -._~/。')
		}
		if domain + path in seen { return error('域名和路径前缀重复。') }
		seen[domain + path] = true
		if item.external {
			if (!item.target.starts_with('http://') && !item.target.starts_with('https://')) || item.target.contains('$') {
				return error('请填写 HTTP 或 HTTPS 上游地址。')
			}
			config.validate_proxy_target(item.target, [])!
		} else if item.target != gateway_welcome_target
			&& (item.target in ['', name, name + '_http'] || item.target.contains('$') || item.target.bytes().any(it < 32)) {
			return error('请选择目标应用的 HTTP 监听器。')
		}
		routes << GatewayRoute{
			external: item.external
			domain:   domain
			path:     if path == '' {
				'/'
			} else {
				path
			}
			target:   item.target
		}
	}
	routes.sort(a.path.len > b.path.len)
	mut text := gateway_marker
	mut targets := map[string]string{}
	mut welcome_emitted := false
	for i, route in routes {
		domain := route.domain
		paths := if route.path == '/' { ['*'] } else { [route.path, route.path + '/*'] }
		welcome_route := !route.external && route.target == gateway_welcome_target
		if welcome_route && !welcome_emitted {
			welcome_emitted = true
			text += '[adapters."${name}/welcome"]
kind = "fixed-response"
options.preset = "welcome"

'
		}
		upstream := if route.external { route.target } else { 'listener:' + route.target }
		if !welcome_route && (legacy || route.external) && upstream !in targets {
			id := 'builtin:${name}/target' + targets.len.str()
			targets[upstream] = id
			upgrade := if upstream.starts_with('https://') {
				''
			} else {
				'upgrade = ["websocket"]\n'
			}
			text += '[engines."${id}"]
kind = "proxy"
upstream = ${json.encode(upstream)}
preserve_host = true
${upgrade}
[adapters."${id}"]
kind = "http-handler"
engine = "engine:${id}"

'
		}
		egress := if welcome_route {
			'adapter:${name}/welcome'
		} else if legacy || route.external {
			'adapter:' + targets[upstream]
		} else {
			upstream
		}
		text += '[[pipelines]]
id = "${name}.route${i}"
group = "site:builtin:${name}"
ingress = "listener:${name}"
match.hosts = ["${domain}", "${domain}:${port}"]
match.paths = ${json.encode(paths)}
egress = ${json.encode(egress)}

'
		if redirect > 0 {
			origin := 'https://' + domain + if port == 443 { '' } else { ':' + port.str() }
			text += '[adapters."${name}/redirect${i}"]
kind = "fixed-response"
options.status = "308"
options.location = "${origin}"
options.append_request_uri = "true"

[[pipelines]]
id = "${name}.redirect${i}"
group = "site:builtin:${name}"
ingress = "listener:${name}_http"
match.hosts = ["${domain}", "${domain}:${redirect}"]
match.paths = ${json.encode(paths)}
egress = "adapter:${name}/redirect${i}"

'
		}
	}
	text += '[adapters."${name}/unmatched"]
kind = "fixed-response"
options.status = "404"
options.body = "Not Found"
'
	mut listeners := [name]
	if redirect > 0 { listeners << name + '_http' }
	for listener in listeners {
		text += '
[[pipelines]]
id = "${listener}.unmatched"
group = "site:builtin:${name}"
ingress = "listener:${listener}"
match.paths = ["*"]
egress = "adapter:${name}/unmatched"
'
	}
	return text
}

pub struct GatewayEditor {
pub:
	source   string
	name     string
	zone     string
	port     int
	redirect int
	original string
	routes   []GatewayRoute
}

// Only replace the generated section. Reject hand-edited rules instead of
// losing custom policies, adapters or concurrent source edits.
pub fn read_gateway(source string, name string) !GatewayEditor {
	text := os.read_file(source)!
	if !text.contains(gateway_marker) { return error('未找到网关路由配置。') }
	doc := toml.parse_text(text)!
	zone := doc.value('engines.' + name + '.options.dns_zone').string()
	port := doc.value('listeners.' + name + '.port').int()
	redirect := doc.value('listeners.' + name + '_http.port').int()
	engines := doc.value('engines').as_map()
	mut legacy := false
	mut routes := []GatewayRoute{}
	for p in doc.value('pipelines').array() {
		if !p.value('id').string().starts_with(name + '.route') { continue }
		egress := p.value('egress').string()
		mut upstream := egress
		if egress == 'adapter:' + name + '/welcome' {
			upstream = 'listener:' + gateway_welcome_target
		} else if egress.starts_with('adapter:') {
			engine := engines[egress.all_after('adapter:')] or { return error('网关目标不存在。') }
			upstream = engine.value('upstream').string()
			if upstream.starts_with('listener:') { legacy = true }
		}
		hosts := p.value('match.hosts').array()
		paths := p.value('match.paths').array()
		if hosts.len == 0 || paths.len == 0 { return error('网关路由格式错误。') }
		path := paths[0].string()
		routes << GatewayRoute{
			domain:   hosts[0].string()
			path:     if path == '*' {
				'/'
			} else {
				path
			}
			external: !upstream.starts_with('listener:')
			target:   if upstream.starts_with('listener:') {
				upstream.all_after('listener:')
			} else {
				upstream
			}
		}
	}
	if text != text.all_before(gateway_marker) + render_gateway_rules(name, zone, port, redirect, routes, legacy)! {
		return error('路由已手动修改，请直接编辑组件源码。')
	}
	return GatewayEditor{ source: source, name: name, zone: zone, port: port, redirect: redirect, original: text, routes: routes }
}

pub fn (editor GatewayEditor) save(routes []GatewayRoute) ! {
	next := editor.original.all_before(gateway_marker) + gateway_rules(editor.name, editor.zone, editor.port, editor.redirect, routes)!
	if os.is_link(editor.source) || os.read_file(editor.source)! != editor.original {
		return error('网关源码已变更，请重新打开。')
	}
	if next != editor.original { component_write(editor.source, next.bytes(), 0o600)! }
}
