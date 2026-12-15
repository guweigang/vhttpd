module host

import net
import net.http
import time

struct DefaultRelayTestUpstream {}

fn (mut upstream DefaultRelayTestUpstream) handle(request http.Request) http.Response {
	return match request.url {
		'/mcp' { http.Response{ status_code: 200, body: 'mcp' } }
		'/admin/runtime/takeover/execute' {
			if request.header.get_custom('x-vhttpd-admin-token') or { '' } == 'local-admin' {
				http.Response{ status_code: 200, body: 'local-app' }
			} else {
				http.Response{ status_code: 403 }
			}
		}
		else { http.Response{ status_code: 404 } }
	}
}

fn test_default_relay_keeps_mcp_grant_and_takeover_lease_independent() ! {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	address := listener.addr()!.str()
	mut server := &http.Server{
		addr: address
		listener: listener
		handler: DefaultRelayTestUpstream{}
		show_startup_message: false
	}
	spawn server.listen_and_serve()
	server.wait_till_running()!
	defer { server.close() }
	mut owner := &DefaultRelay{token: 'fixture'}
	mut gateway := DefaultRelayGateway{owner: owner}
	mcp := http.Request{method: .post, url: '/fixture/mcp'}
	takeover := http.Request{
		method: .post
		url: '/fixture/takeover'
		data: '{"method":"POST","application_id":"app","installation_id":"install","local_engine_id":"engine","app_id":"open","account":"test"}'
	}
	assert gateway.handle(mcp).status_code == 401
	assert gateway.handle(takeover).status_code == 403
	base := 'http://' + address
	owner.set_mcp(base + '/mcp')
	receiver := RelayReceiver{
		admin: base
		token: 'local-admin'
		selection: TakeoverSelection{
			application_id: 'app'
			installation_id: 'install'
			local_engine_id: 'engine'
			open_app_id: 'open'
			accounts: ['test']
		}
		expires_ms: time.now().unix_milli() + 60000
	}
	owner.set_receiver(receiver)!
	assert gateway.handle(mcp).body == 'mcp'
	assert gateway.handle(takeover).body == 'local-app'
	owner.set_mcp('')
	assert gateway.handle(mcp).status_code == 401
	assert gateway.handle(takeover).body == 'local-app'
	owner.set_mcp(base + '/mcp')
	owner.clear_receiver(base)
	assert gateway.handle(takeover).status_code == 403
	assert gateway.handle(mcp).body == 'mcp'
}
