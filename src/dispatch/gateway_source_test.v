module dispatch

import config

fn test_gateway_network_regex_keeps_order() ! {
	plan := config.compile_v2_runtime_plan(config.V2Config{
		listeners: {
			'web': config.V2ListenerSpec{ protocol: 'http', transport: 'tcp', host: '127.0.0.1', port: 8080, client_address: config.V2ClientAddress{ mode: 'xff', trusted_proxies: ['10.0.0.0/8'] } }
		}
		adapters:  {
			'ok': config.V2AdapterSpec{ kind: 'fixed-response', options: {
				'status': '200'
			} }
		}
		pipelines: [
			config.V2PipelineSpec{ id: 'office', ingress: 'listener:web', match: config.V2MatchSpec{ path_regexp: '^/ops$', host_suffixes: ['example.test'], source_cidrs: ['192.0.2.0/24'] }, egress: 'adapter:ok' },
			config.V2PipelineSpec{ id: 'deny', ingress: 'listener:web', match: config.V2MatchSpec{ paths: ['*'] }, egress: 'adapter:ok' },
		]
	}, '', false)!
	for peer, expected in {
		'10.0.0.7': 'office'
		'8.8.8.8':  'deny'
		'':         'deny'
	} {
		ex := http_request_exchange(
			method:      'GET'
			path:        '/ops'
			remote_addr: peer
			headers:     {
				'host':            'EXAMPLE.TEST:443'
				'x-forwarded-for': '192.0.2.1'
			}
		)
		selected := match_basic_http_pipeline(plan, 'web', ex) or { panic('no route') }
		assert selected.id == expected
		second := match_basic_http_pipeline_with_adapters(plan, 'web', ex, adapter_descriptors_from_plan(plan)) or { panic('no route') }
		assert second.id == expected
	}
}
