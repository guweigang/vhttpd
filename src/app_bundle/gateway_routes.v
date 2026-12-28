module app_bundle

import crypto.sha256
import config
import toml
import json2 as json

pub struct GatewayRoute {
pub mut:
	domain    string
	path      string = '/'
	target    string
	external  bool
	exact     bool
	http_only bool
	read_timeout_ms int // External proxy only. Zero preserves the HTTP client default.
	site      string
}

pub const gateway_welcome_target = 'builtin:welcome'

pub const gateway_marker = '\n# Workbench gateway routes v1\n'

fn gateway_rules(name string, zone string, port int, redirect int, input []GatewayRoute) !string {
	return render_gateway_rules(name, zone, port, redirect, input, false)
}

pub fn render_gateway_rules(name string, zone string, port int, redirect int, input []GatewayRoute, legacy bool) !string {
	effective_input := if input.len == 0 {
		[GatewayRoute{ domain: zone, path: '/', target: gateway_welcome_target }]
	} else {
		input
	}
	mut routes := []GatewayRoute{}
	mut seen := map[string]bool{}
	for item in effective_input {
		if item.read_timeout_ms < 0 || item.read_timeout_ms > 3600000
			|| (!item.external && item.read_timeout_ms != 0) {
			return error('读取超时仅适用于外部代理，范围为 0 到 3600000 毫秒。')
		}
		if item.site != '' && !valid_component_id(item.site) {
			return error('invalid_gateway_site')
		}
		domain := item.domain.trim_space().to_lower()
		sub := domain.all_before_last('.' + zone)
		if domain != zone && (!domain.ends_with('.' + zone) || sub.len == 0 || sub.len > 63
			|| domain.len > 253 || sub.starts_with('-') || sub.ends_with('-')
			|| !sub.bytes().all(it.is_alnum() || it == 45)) {
			return error('路由域名须为根域名或其一级子域名。')
		}
		path := item.path.trim_space().trim_right('/')
		if item.exact && path != '' && item.path.trim_space() != path {
			return error('精确路径不能以 / 结尾。')
		}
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
			site:      item.site
			exact:     item.exact
			http_only: item.external && item.http_only
			read_timeout_ms: item.read_timeout_ms
			external:  item.external
			domain:    domain
			path:      if path == '' {
				'/'
			} else {
				path
			}
			target:    item.target
		}
	}
	routes.sort(a.path.len > b.path.len)
	mut text := gateway_marker
	mut targets := map[string]string{}
	mut welcome_emitted := false
	mut redirect_all := map[string]bool{}
	for route in routes {
		if route.exact { redirect_all[route.domain] = true }
	}
	mut redirected := map[string]bool{}
	for i, route in routes {
		group := if route.site == '' { 'site:builtin:' + name } else { 'site:' + route.site }
		domain := route.domain
		paths := if route.exact {
			[route.path]
		} else if route.path == '/' {
			['*']
		} else {
			[route.path, route.path + '/*']
		}
		welcome_route := !route.external && route.target == gateway_welcome_target
		if welcome_route && !welcome_emitted {
			welcome_emitted = true
			text += '[adapters."${name}/welcome"]
kind = "fixed-response"
options.preset = "welcome"

'
		}
		upstream := if route.external { route.target } else { 'listener:' + route.target }
		// Timeout is an engine property. Routes sharing an origin can have different budgets.
		target_key := '${route.read_timeout_ms}:${route.http_only}:${upstream}'
		if !welcome_route && (legacy || route.external) && target_key !in targets {
			id := 'builtin:${name}/target' + targets.len.str()
			targets[target_key] = id
			upgrade := if route.http_only || upstream.starts_with('https://') {
				''
			} else {
				'upgrade = ["websocket"]\n'
			}
			timeout := if route.read_timeout_ms > 0 { 'read_timeout_ms = ${route.read_timeout_ms}\n' } else { '' }
			text += '[engines."${id}"]
kind = "proxy"
upstream = ${json.encode(upstream)}
preserve_host = true
${timeout}${upgrade}
[adapters."${id}"]
kind = "http-handler"
engine = "engine:${id}"

'
		}
		egress := if welcome_route {
			'adapter:${name}/welcome'
		} else if legacy || route.external {
			'adapter:' + targets[target_key]
		} else {
			upstream
		}
		text += '[[pipelines]]
id = "${name}.route${i}"
group = "${group}"
ingress = "listener:${name}"
match.hosts = ["${domain}", "${domain}:${port}"]
match.paths = ${json.encode(paths)}
egress = ${json.encode(egress)}

'
		if redirect > 0 && !redirected[domain] {
			// Exact allowlists apply to HTTPS. Keep the domain-wide HTTP redirect.
			if redirect_all[domain] { redirected[domain] = true }
			redirect_paths := if redirect_all[domain] { ['*'] } else { paths }
			origin := 'https://' + domain + if port == 443 { '' } else { ':' + port.str() }
			text += '[adapters."${name}/redirect${i}"]
kind = "fixed-response"
options.status = "308"
options.location = "${origin}"
options.append_request_uri = "true"

[[pipelines]]
id = "${name}.redirect${i}"
group = "${group}"
ingress = "listener:${name}_http"
match.hosts = ["${domain}", "${domain}:${redirect}"]
match.paths = ${json.encode(redirect_paths)}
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

pub struct GatewayView {
pub:
	name     string
	zone     string
	port     int
	redirect int
	routes   []GatewayRoute
	revision string
	migrate  bool
	read_only bool
}

pub fn parse_gateway(text string, name string) !GatewayView {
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
		mut http_only := false
		mut read_timeout_ms := 0
		if egress == 'adapter:' + name + '/welcome' {
			upstream = 'listener:' + gateway_welcome_target
		} else if egress.starts_with('adapter:') {
			engine := engines[egress.all_after('adapter:')] or { return error('网关目标不存在。') }
			upstream = engine.value('upstream').string()
			if 'read_timeout_ms' in engine.as_map() {
				read_timeout_ms = engine.value('read_timeout_ms').int()
			}
			if upstream.starts_with('listener:') { legacy = true }
			http_only = upstream.starts_with('http://') && 'upgrade' !in engine.as_map()
		}
		hosts := p.value('match.hosts').array()
		paths := p.value('match.paths').array()
		if hosts.len == 0 || paths.len == 0 { return error('网关路由格式错误。') }
		path := paths[0].string()
		group := p.value('group').string()
		routes << GatewayRoute{
			domain:    hosts[0].string()
			site:      if group.starts_with('site:') && group != 'site:builtin:' + name {
				group.all_after('site:')
			} else {
				''
			}
			exact:     paths.len == 1 && path != '*'
			http_only: http_only
			read_timeout_ms: read_timeout_ms
			path:      if path == '*' {
				'/'
			} else {
				path
			}
			external:  !upstream.starts_with('listener:')
			target:    if upstream.starts_with('listener:') {
				upstream.all_after('listener:')
			} else {
				upstream
			}
		}
	}

	if routes.len == 0 || zone == '' || port < 1 || doc.value('engines.' + name + '.entry').string() != 'builtin:acme' {
		return error('invalid_gateway')
	}
	mut hosts := []string{}
	for certificate in doc.value('listeners.' + name + '.tls.certificates').array() {
		for host in certificate.value('hosts').array() { hosts << host.string().to_lower() }
	}
	if zone !in hosts || '*.' + zone !in hosts { return error('gateway_certificate_scope') }
	rules := render_gateway_rules(name, zone, port, redirect, routes, legacy)!
	// Compare parsed values only on a byte mismatch. TOML table order and
	// comments are insignificant, but array (especially pipeline) order is not.
	mut read_only := false
	if text.contains(gateway_marker) {
		expected := text.all_before(gateway_marker) + rules
		if text != expected {
			canonical := toml.parse_text(expected)!
			read_only = encode_value(doc.to_any()) != encode_value(canonical.to_any())
		}
	}
	return GatewayView{ read_only: read_only, name: name, zone: zone, port: port, redirect: redirect, routes: routes, revision: sha256.hexhash(text) }
}
