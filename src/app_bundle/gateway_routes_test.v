module app_bundle

import toml

fn test_gateway_exact_allowlist_and_websocket_policy_roundtrip() ! {
	header := '[engines.gateway]
entry = "builtin:acme"
options.dns_zone = "example.test"
[listeners.gateway]
port = 443
[[listeners.gateway.tls.certificates]]
hosts = ["example.test", "*.example.test"]
[listeners.gateway_http]
port = 80
'
	plain := GatewayRoute{
		domain:    'mail.example.test'
		path:      '/'
		external:  true
		http_only: true
		exact:     true
		site:      'mail'
		target:    'http://127.0.0.1:8765'
	}
	routes := [plain, GatewayRoute{ ...plain, path: '/manage' },
		GatewayRoute{ ...plain, path: '/relay', http_only: false }]
	rules := render_gateway_rules('gateway', 'example.test', 443, 80, routes, false)!
	view := parse_gateway(header + rules, 'gateway')!
	assert view.routes.len == routes.len
	for route in routes {
		assert route in view.routes
	}
	doc := toml.parse_text(rules)!
	assert doc.value('engines').as_map().len == 2
	mut redirects := 0
	for p in doc.value('pipelines').array() {
		if p.value('group').string() != 'site:mail' { continue }
		paths := p.value('match.paths').array().map(it.string())
		if p.value('ingress').string() == 'listener:gateway_http' {
			assert paths == ['*']
			redirects++
		} else {
			assert paths.len == 1 && paths[0] in ['/', '/manage', '/relay']
		}
	}
	assert redirects == 1
}
