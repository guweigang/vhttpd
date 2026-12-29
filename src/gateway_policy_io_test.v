module main

import net
import net.http
import netmatch
import runtime_plan

fn test_final_route_cache_partitions() ! {
	rt := HttpRoutingRuntime{ listener_id: 'backend' }
	r := RuntimeRouteRule{ pipeline_id: 'a', egress_ref: 'adapter:service' }
	plain := rt.response_cache_key(r, 'GET', '/item', '/item', 'https', 'demo.test', none)
	f := &netmatch.Facts{ source: netmatch.Trust{}.resolve('192.0.2.1', []) }
	key := rt.response_cache_key(r, 'GET', '/item', '/item', 'https', 'demo.test', f)
	assert key == plain
	assert !key.contains('192.0.2.1') && key.starts_with('gateway-v2:')
	other := &netmatch.Facts{ source: netmatch.Trust{}.resolve('192.0.2.2', []) }
	assert key == rt.response_cache_key(r, 'GET', '/item', '/item', 'https', 'demo.test', other)
	private_rule := RuntimeRouteRule{ ...r, cache_vary_ip: true }
	private_key := rt.response_cache_key(private_rule, 'GET', '/item', '/item', 'https', 'demo.test', f)
	assert private_key != key
	assert private_key != rt.response_cache_key(private_rule, 'GET', '/item', '/item', 'https', 'demo.test', other)
	assert rt.response_cache_key(private_rule, 'GET', '/item', '/item', 'https', 'demo.test', none) == ''
	assert key != rt.response_cache_key(RuntimeRouteRule{ ...r, egress_ref: 'adapter:other' }, 'GET', '/item', '/item', 'https', 'demo.test', f)
	assert key != HttpRoutingRuntime{ listener_id: 'other' }.response_cache_key(r, 'GET', '/item', '/item', 'https', 'demo.test', f)
	assert key != rt.response_cache_key(r, 'HEAD', '/item', '/item', 'https', 'demo.test', f)
	assert key != rt.response_cache_key(r, 'GET', '/item', '/alias', 'https', 'demo.test', f)
	assert key != rt.response_cache_key(r, 'GET', '/item', '/item', 'http', 'demo.test', f)
	second := RuntimeRouteRule{ ...r, pipeline_id: 'b' }
	assert key != rt.response_cache_key(second, 'GET', '/item', '/item', 'https', 'demo.test', f)
}

fn test_background_preview_uses_socket_and_preserves_original_header_chain() ! {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	defer { listener.close() or {} }
	addr := listener.addr()!
	mut peer := net.dial_tcp(addr.str())!
	defer { peer.close() or {} }
	mut conn := listener.accept()!
	defer { conn.close() or {} }
	fd := conn.sock.handle
	mut app := &App{}
	app.plan = runtime_plan.RuntimePlan{
		listeners: {
			'web': runtime_plan.ListenerPlan{
				source_enabled: true
				trust:          netmatch.trust('xff', [
					'127.0.0.1/32',
					'10.0.0.0/8',
				], 4, 128)!
			}
		}
		engines:   {
			'js': runtime_plan.EnginePlan{ kind: 'vjsx' }
		}
	}
	app.pipelines = PipelineRuntime{
		http: HttpRoutingRuntime{
			listener_id:    'web'
			source_enabled: true
			rules:          [
				RuntimeRouteRule{
					engine_id:     'js'
					match_path:    ['/slow']
					match_headers: {
						'x-forwarded-for': '192.0.2.1'
					}
					network:       netmatch.conditions([], ['192.0.2.0/24'], [], unsafe { nil })!
				},
				RuntimeRouteRule{ match_path: ['*'], status: 403, executor: 'none' },
			]
		}
	}
	mut req := http.Request{ method: .post, url: '/slow' }
	req.header.add(.x_forwarded_for, '192.0.2.1, 10.0.0.1')
	assert app.background_http_request(req, fd)
	assert req.header.values(.x_forwarded_for) == ['192.0.2.1, 10.0.0.1']
	assert !app.background_http_request(req, -1)
	req.header.add(.x_forwarded_for, '192.0.2.2')
	assert !app.background_http_request(req, fd)
}
