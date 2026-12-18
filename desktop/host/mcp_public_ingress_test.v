module host

import config

fn test_mcp_public_ingress_resolves_the_bound_hub_and_each_origin() ! {
	source := $embed_file('../../examples/config/mcp-relay-public-v2.toml').to_string()
	connection := SharedRelay{relay_id: 'edge', url: 'wss://mcp.example.test/vhttpd/relay', token: 'change-me'}
	separate := mcp_public_ingress(config.load_runtime_plan_text(source, '')!, connection)!
	assert separate.mcp_origin == 'http://127.0.0.1:19930/mcp'
	assert separate.relay_origin == 'http://127.0.0.1:19931/vhttpd/relay'

	same_listener := source.replace('[listeners.relay]\nprotocol = "websocket"\ntransport = "tcp"\nhost = "127.0.0.1"\nport = 19931\n', '').replace('listener = "listener:relay"', 'listener = "listener:web"')
	shared := mcp_public_ingress(config.load_runtime_plan_text(same_listener, '')!, connection)!
	assert shared.relay_origin == 'http://127.0.0.1:19930/vhttpd/relay'

	if _ := mcp_public_ingress(config.load_runtime_plan_text(source, '')!,
		SharedRelay{...connection, token: 'mismatch'}) {
		assert false, 'An unrelated Hub must not produce gateway origins'
	}
}
