module main

import config
import dispatch
import executor
import net.websocket
import os
import relay
import time
import upstream.transport
import worker

struct RelayAuthMockExecutor {
	executor.DisabledLogicExecutor
}

fn (_ RelayAuthMockExecutor) kind() string { return 'mock-relay-http' }

fn (_ RelayAuthMockExecutor) dispatch_http(mut _ executor.AppFacade, req executor.HttpLogicDispatchRequest) !executor.HttpLogicDispatchOutcome {
	if req.path == '/relay/auth' {
		if req.req.data.contains('"token":"token-alice"') {
			return executor.HttpLogicDispatchOutcome{
				kind:     .response
				response: transport.WorkerResponse{
					status:  200
					headers: { 'content-type': 'application/json' }
					body:    '{"ok":true,"principal_id":"user-alice","scopes":"deploy,takeover"}'
				}
			}
		}
		if req.req.data.contains('"token":"token-bob"') {
			return executor.HttpLogicDispatchOutcome{
				kind:     .response
				response: transport.WorkerResponse{
					status:  200
					headers: { 'content-type': 'application/json' }
					body:    '{"ok":true,"principal_id":"user-bob","scopes":"deploy"}'
				}
			}
		}
		return executor.HttpLogicDispatchOutcome{
			kind:     .response
			response: transport.WorkerResponse{
				status:  401
				headers: { 'content-type': 'application/json' }
				body:    '{"ok":false,"error":"invalid_token"}'
			}
		}
	}
	if req.path == '/relay/auth/takeover' {
		principal := req.req.header.get_custom('x-vhttpd-relay-principal') or { '' }
		if (principal == 'user-alice' && req.req.data.contains('"app_id":"env-alice"'))
			|| (principal == 'user-bob' && req.req.data.contains('"app_id":"env-bob"')) {
			return executor.HttpLogicDispatchOutcome{
				kind:     .response
				response: transport.WorkerResponse{
					status:  200
					headers: { 'content-type': 'application/json' }
					body:    '{"ok":true}'
				}
			}
		}
		return executor.HttpLogicDispatchOutcome{
			kind:     .response
			response: transport.WorkerResponse{
				status:  403
				headers: { 'content-type': 'application/json' }
				body:    '{"ok":false}'
			}
		}
	}
	principal := req.req.header.get_custom('x-vhttpd-relay-principal') or { '' }
	carrier := req.req.header.get_custom('x-vhttpd-relay-carrier-id') or { '' }
	route := req.req.header.get_custom('x-vhttpd-relay-route') or { '' }
	return executor.HttpLogicDispatchOutcome{
		kind:     .response
		response: transport.WorkerResponse{
			status:  200
			headers: { 'content-type': 'application/json' }
			body:    '{"path":"${req.path}","route":"${route}","principal":"${principal}","carrier":"${carrier}","body":${if req.req.data != '' { req.req.data } else { '{}' }}}'
		}
	}
}

fn build_multi_session_relay_test_app() !&App {
	dir := os.join_path(os.temp_dir(), 'vhttpd-relay-multi-${os.getpid()}-${time.now().unix_micro()}')
	os.mkdir_all(dir)!
	defer { os.rmdir_all(dir) or {} }
	cfg_path := os.join_path(dir, 'vhttpd.toml')
	os.write_file(cfg_path, 'version = 2
[listeners.web]
protocol = "http"
port = 18910

[engines.cloud]
kind = "vjsx"
entry = "app.mts"

[adapters.cloud_auth]
kind = "http-handler"
engine = "engine:cloud"

[adapters.cloud_rpc]
kind = "http-handler"
engine = "engine:cloud"

[adapters.takeover_ctrl]
kind = "debug-control"
options.route = "debug/http"

[relays.workbench]
mode = "hub"
carrier = "websocket"
listener = "listener:web"
path = "/relay"
multi_session = true
auth_adapter = "adapter:cloud_auth"
auth_route = "relay/auth"

[[pipelines]]
id = "workbench/remote/capabilities"
ingress = "relay:workbench"
egress = "adapter:cloud_rpc"

[[pipelines]]
id = "debug/control"
ingress = "relay:workbench"
egress = "adapter:takeover_ctrl"
')!
	plan := config.load_runtime_plan_file(cfg_path)!
	mut app := &App{
		plan:  plan
		relay: relay.new_runtime(plan)!
		engines: EngineRuntime{
			primary: &worker.WorkerState{
				logic_executor: RelayAuthMockExecutor{}
			}
			additional: {
				'cloud': &worker.WorkerState{
					logic_executor: RelayAuthMockExecutor{}
				}
			}
		}
	}
	app.pipelines = PipelineRuntime.new(app.plan, 'web', []RuntimeRouteRule{}, '', '',
		map[string]string{}, app.engines.additional.clone())
	return app
}

fn test_multi_session_dynamic_auth_and_http_handler_dispatch() ! {
	mut app := build_multi_session_relay_test_app()!
	descriptor := app.relay.descriptors['workbench']
	assert descriptor.multi_session
	assert descriptor.auth_adapter == 'adapter:cloud_auth'
	assert descriptor.auth_route == 'relay/auth'

	mut bad_state := app.build_relay_websocket_state(descriptor, 'GET', '/relay', {}, {}, '127.0.0.1', 'req-bad', 'trace-bad')
	bad_state.conn_id = 'carrier-bad'
	bad_state.lifecycle.mark_open()
	bad_hello := relay.registration_hello_frame(relay.RegistrationRequest{
		node_id:      'bad-node'
		relay_id:     'workbench'
		mode:         .agent
		carrier:      'websocket'
		token:        'wrong-token'
		trace_id:     'trace-bad'
		max_channels: 8
	})!
	mut bad_client := &websocket.Client{}
	relay_websocket_message_cb(mut bad_client, &websocket.Message{ opcode: .text_frame, payload: relay.encode_frame(bad_hello)!.bytes() }, bad_state) or {}
	assert !app.relay.carriers.session_registered('workbench', 'carrier-bad')

	mut alice_state := app.build_relay_websocket_state(descriptor, 'GET', '/relay', {}, {}, '127.0.0.1', 'req-a', 'trace-a')
	alice_state.conn_id = 'carrier-alice'
	alice_state.lifecycle.mark_open()
	alice_hello := relay.registration_hello_frame(relay.RegistrationRequest{
		node_id:      'alice-node'
		relay_id:     'workbench'
		mode:         .agent
		carrier:      'websocket'
		token:        'token-alice'
		trace_id:     'trace-a'
		max_channels: 8
	})!
	mut alice_client := &websocket.Client{}
	relay_websocket_message_cb(mut alice_client, &websocket.Message{ opcode: .text_frame, payload: relay.encode_frame(alice_hello)!.bytes() }, alice_state)!
	assert alice_state.auth_identity.authenticated
	assert alice_state.auth_identity.principal_id == 'user-alice'
	assert app.relay.carriers.session_registered('workbench', 'carrier-alice')

	mut bob_state := app.build_relay_websocket_state(descriptor, 'GET', '/relay', {}, {}, '127.0.0.1', 'req-b', 'trace-b')
	bob_state.conn_id = 'carrier-bob'
	bob_state.lifecycle.mark_open()
	bob_hello := relay.registration_hello_frame(relay.RegistrationRequest{
		node_id:      'bob-node'
		relay_id:     'workbench'
		mode:         .agent
		carrier:      'websocket'
		token:        'token-bob'
		trace_id:     'trace-b'
		max_channels: 8
	})!
	mut bob_client := &websocket.Client{}
	relay_websocket_message_cb(mut bob_client, &websocket.Message{ opcode: .text_frame, payload: relay.encode_frame(bob_hello)!.bytes() }, bob_state)!
	assert bob_state.auth_identity.principal_id == 'user-bob'
	// Both concurrent carriers stay registered without evicting each other.
	assert app.relay.carriers.session_registered('workbench', 'carrier-alice')
	assert app.relay.carriers.session_registered('workbench', 'carrier-bob')

	// Spoofed auth_principal_id in client frame metadata must be overwritten by trusted identity.
	spoofed := relay.WireFrame{
		version:    relay.wire_version
		kind:       .open
		id:         'frm-cap-1'
		trace_id:   'trace-cap-1'
		channel_id: 'ch-cap-1'
		route:      'workbench/remote/capabilities'
		metadata:   {
			'relay_id':          'workbench'
			'auth_principal_id': 'spoofed-admin'
		}
		headers:    {
			'x-vhttpd-relay-principal': 'spoofed-header'
		}
		body:       '{"hello":"world"}'
	}
	stamped := relay_stamp_authenticated_frame(spoofed, 'carrier-alice', alice_state.auth_identity)
	assert stamped.metadata['auth_principal_id'] == 'user-alice'
	outcomes := app.dispatch_relay_ingress_frame('workbench', 'carrier-alice', stamped, time.now().unix_milli())
	assert outcomes.len == 1
	assert outcomes[0].status == 200
	assert outcomes[0].body.contains('"principal":"user-alice"')
	assert outcomes[0].body.contains('"carrier":"carrier-alice"')
	assert outcomes[0].body.contains('"path":"/workbench/remote/capabilities"')
	assert !outcomes[0].body.contains('spoofed')

	// Detaching Alice must not affect Bob.
	relay_websocket_finalize(mut alice_state)
	assert !app.relay.carriers.session_registered('workbench', 'carrier-alice')
	assert app.relay.carriers.session_registered('workbench', 'carrier-bob')
}

fn test_multi_tenant_concurrent_takeover_leases() ! {
	mut app := build_multi_session_relay_test_app()!
	_ := app.relay.carriers.bind_session('workbench', 'carrier-alice')!
	_ := app.relay.carriers.bind_session('workbench', 'carrier-bob')!
	now := time.now().unix_milli()

	// Alice cannot start takeover for Bob's env.
	forbidden_frame := relay.WireFrame{
		version:    relay.wire_version
		kind:       .open
		id:         'tk-forbid'
		trace_id:   'tr-forbid'
		channel_id: 'ch-forbid'
		route:      'debug/control'
		metadata:   {
			'relay_id':          'workbench'
			'auth_principal_id': 'user-alice'
			'auth_scopes':       'deploy,takeover'
		}
		body:       '{"action":"start","app_id":"env-bob","accounts":["op-b"],"ttl_ms":60000}'
	}
	forbidden := app.dispatch_relay_ingress_frame('workbench', 'carrier-alice', forbidden_frame, now)
	assert forbidden.len == 1
	assert forbidden[0].status == 403

	// Alice and Bob concurrently start takeover leases for their own environments.
	alice_start := app.dispatch_relay_ingress_frame('workbench', 'carrier-alice', relay.WireFrame{
		...forbidden_frame
		id:         'tk-alice'
		trace_id:   'tr-alice'
		channel_id: 'ch-alice'
		body:       '{"action":"start","app_id":"env-alice","accounts":["op-a"],"ttl_ms":60000}'
	}, now)
	assert alice_start.len == 1
	assert alice_start[0].status == 200

	bob_start := app.dispatch_relay_ingress_frame('workbench', 'carrier-bob', relay.WireFrame{
		...forbidden_frame
		id:         'tk-bob'
		trace_id:   'tr-bob'
		channel_id: 'ch-bob'
		metadata:   {
			'relay_id':          'workbench'
			'auth_principal_id': 'user-bob'
			'auth_scopes':       'deploy,takeover'
		}
		body:       '{"action":"start","app_id":"env-bob","accounts":["op-b"],"ttl_ms":60000}'
	}, now)
	assert bob_start.len == 1
	assert bob_start[0].status == 200

	mut reg := app.takeovers
	lease_a := reg.admit('env-alice', 'op-a', now)!
	defer { reg.finish() }
	assert lease_a.binding.carrier_id == 'carrier-alice'
	lease_b := reg.admit('env-bob', 'op-b', now)!
	defer { reg.finish() }
	assert lease_b.binding.carrier_id == 'carrier-bob'

	// Outbound delivery targets exact carrier without colliding.
	out_a := app.relay.prepare_outbound_delivery_for_carrier(dispatch.relay_delivery_outcome('relay:workbench', {
		'frame_kind': 'open'
		'frame_id':   'out-a'
		'channel_id': 'out-a'
		'trace_id':   'out-a'
		'route':      'debug/http'
	}), 'carrier-alice')
	assert out_a.action == .ready
	assert out_a.carrier_id == 'carrier-alice'

	out_b := app.relay.prepare_outbound_delivery_for_carrier(dispatch.relay_delivery_outcome('relay:workbench', {
		'frame_kind': 'open'
		'frame_id':   'out-b'
		'channel_id': 'out-b'
		'trace_id':   'out-b'
		'route':      'debug/http'
	}), 'carrier-bob')
	assert out_b.action == .ready
	assert out_b.carrier_id == 'carrier-bob'
}
