module config

const internal_example = 'version = 2
[listeners.gateway]
protocol = "http"
port = 18080
[listeners.api]
protocol = "http"
transport = "internal"
[adapters.reply]
kind = "fixed-response"
options.status = "200"
[[pipelines]]
id = "gateway.api"
ingress = "listener:gateway"
match.paths = ["*"]
egress = "listener:api"
[[pipelines]]
id = "api.reply"
ingress = "listener:api"
match.paths = ["*"]
egress = "adapter:reply"
'

fn test_internal_transport_validation() ! {
	plan := load_runtime_plan_text(internal_example, '')!
	assert plan.listeners['api'].transport == 'internal'
	assert plan.listeners['api'].port == 0
	assert plan.listeners['api'].host == ''
	for field in ['port = 0', 'port = 18081', 'host = "127.0.0.1"', 'tls.enabled = false',
		'tls.cert = "file"', '[control]\nlistener = "listener:api"'] {
		bad := internal_example.replace('[adapters.reply]', field + '\n[adapters.reply]')
		load_runtime_plan_text(bad, '') or {
			assert err.msg().contains('invalid_internal_listener:api'), err.msg()
			continue
		}
		assert false, field
	}
}

fn test_internal_transport_rejects_unsupported_roles() {
	cases := {
		'internal_listener_requires_network_entry': internal_example.replace('port = 18080', 'transport = "internal"')
		'invalid_internal_listener:api':            internal_example.replace('protocol = "http"', 'protocol = "websocket"')
		'gateway_target_invalid:api':               internal_example + '[engines.old]\nkind = "proxy"\nupstream = "listener:api"\n'
		'internal_listener_relay_ingress:api':      internal_example + '[relays.r]\nmode = "hub"\nlistener = "listener:api"\n'
	}
	for expected, source in cases {
		load_runtime_plan_text(source, '') or {
			assert err.msg().contains(expected), err.msg()
			continue
		}
		assert false, expected
	}
}
