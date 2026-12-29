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
		GatewayRoute{ ...plain, path: '/mcp', read_timeout_ms: 90000 },
		GatewayRoute{ ...plain, path: '/relay', http_only: false }]
	rules := render_gateway_rules('gateway', 'example.test', 443, 80, routes, false)!
	view := parse_gateway(header + rules, 'gateway')!
	assert !view.read_only
	pretty := rules.replace('kind = "proxy"\nupstream', '# reformatted\nkind="proxy"\nupstream')
	assert pretty != rules
	formatted := parse_gateway(header + pretty, 'gateway')!
	assert !formatted.read_only && formatted.routes == view.routes
	assert formatted.revision != view.revision
	extended := parse_gateway(header + rules.replace('preserve_host = true', 'preserve_host = true\nfuture_option = "retained"'), 'gateway')!
	assert extended.read_only && extended.routes == view.routes
	for predicate in ['source_cidrs = ["192.0.2.0/24"]', 'host_suffixes = ["example.test"]',
		'source_countries = ["JP"]'] {
		protected := rules.replace('match.hosts =', 'match.' + predicate + '\nmatch.hosts =')
		snapshot := parse_gateway(header + protected, 'gateway')!
		assert snapshot.read_only && snapshot.routes == view.routes
	}
	assert view.routes.len == routes.len
	for route in routes {
		assert route in view.routes
	}
	doc := toml.parse_text(rules)!
	assert doc.value('engines').as_map().len == 3
	assert rules.count('read_timeout_ms = 90000') == 1
	mut redirects := 0
	for p in doc.value('pipelines').array() {
		if p.value('group').string() != 'site:mail' { continue }
		paths := p.value('match.paths').array().map(it.string())
		if p.value('ingress').string() == 'listener:gateway_http' {
			assert paths == ['*']
			redirects++
		} else {
			assert paths.len == 1 && paths[0] in ['/', '/manage', '/relay', '/mcp']
			target := p.value('egress').string().all_after('adapter:')
			engine := doc.value('engines').as_map()[target]!
			assert ('read_timeout_ms' in engine.as_map()) == (paths[0] == '/mcp')
		}
	}
	assert redirects == 1
}

fn test_gateway_write_requires_capabilities_for_installed_options() ! {
	plain := GatewayRoute{ domain: 'example.test', path: '/', external: true, target: 'http://127.0.0.1:8060' }
	timed := GatewayRoute{ ...plain, path: '/mcp', read_timeout_ms: 90000 }
	legacy := GatewayChange{ routes: [plain] }
	legacy.check_options([plain])!
	mut reason := ''
	legacy.check_options([plain, timed]) or { reason = err.msg() }
	assert reason == gateway_timeout_upgrade
	modern := GatewayChange{ ...legacy, timeout_options: true }
	modern.check_options([plain, timed])!
	modern.check_options([GatewayRoute{ ...timed, exact: true }]) or { reason = err.msg() }
	assert reason == gateway_match_upgrade
}
