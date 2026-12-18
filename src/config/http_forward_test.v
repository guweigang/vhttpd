module config

fn test_forward_listener_references_are_validated() ! {
	backend := V2ListenerSpec{ protocol: 'http', transport: 'tcp', host: '127.0.0.1', port: 8080 }
	mut cfg := V2Config{
		listeners: {
			'edge': V2ListenerSpec{ ...backend, port: 8443 }
			'app':  backend
		}
		adapters:  {
			'reply': V2AdapterSpec{ kind: 'fixed-response', options: {
				'status': '200'
			} }
		}
		pipelines: [
			V2PipelineSpec{ id: 'edge.route', ingress: 'listener:edge', egress: 'listener:app' },
			V2PipelineSpec{ id: 'app.route', ingress: 'listener:app', egress: 'adapter:reply' },
		]
	}
	plan := compile_v2_runtime_plan(cfg, '', false)!
	assert plan.pipelines[0].egress.str() == 'listener:app'
	assert plan.engines.len == 0
	for id in ['edge', 'missing'] {
		cfg.pipelines[0].egress = 'listener:' + id
		compile_v2_runtime_plan(cfg, '', false) or { continue }
		assert false, id
	}
	cfg.pipelines[0].egress = 'listener:app'
	cfg.pipelines[1].egress = 'listener:edge'
	mut cycle := false
	compile_v2_runtime_plan(cfg, '', false) or { cycle = err.msg().starts_with('http_forward_cycle:') }
	assert cycle
	cfg.pipelines[1].egress = 'adapter:reply'
	cfg.control.listener = 'listener:app'
	mut blocked := false
	compile_v2_runtime_plan(cfg, '', false) or { blocked = err.msg().starts_with('http_forward_control_listener:') }
	assert blocked
}
