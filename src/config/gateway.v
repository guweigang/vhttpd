module config

import runtime_plan

// Resolve on the destination after composing includes. Do not let a missing
// backend silently forward to a stale port or the control plane.
fn gateway_origin(cfg V2Config, ref string) !string {
	id := ref.all_after('listener:')
	listener := cfg.listeners[id] or { return error('gateway_target_missing:' + id) }
	if ref == cfg.control.listener.trim_space() || listener.protocol != 'http'
		|| listener.transport !in ['', 'tcp'] || listener.port !in 1 .. 65536
		|| listener.host !in ['127.0.0.1', '0.0.0.0'] || compile_v2_tls_plan(listener.tls).enabled {
		return error('gateway_target_invalid:' + id)
	}
	mut found := false
	for pipeline in cfg.pipelines {
		if pipeline.ingress.trim_space() != ref { continue }
		found = true
		if pipeline.egress.starts_with('listener:') {
			return error('gateway_target_recursive:' + id)
		}
		if adapter := cfg.adapters[pipeline.egress.all_after('adapter:')] {
			if engine := cfg.engines[adapter.engine.all_after('engine:')] {
				if engine.kind == 'proxy' && engine.upstream.starts_with('listener:') {
					return error('gateway_target_recursive:' + id)
				}
			}
		}
	}
	if !found { return error('gateway_target_missing:' + id) }
	return 'http://127.0.0.1:' + listener.port.str()
}

// Forward edges share one request. Only the destination owns response
// rendering, caching and rewrites. Admission checks run on both pipelines.
fn validate_http_forwards(plan runtime_plan.RuntimePlan) ! {
	mut edges := map[string][]string{}
	for p in plan.pipelines {
		if p.egress.domain != .listener { continue }
		from := p.ingress.id
		to := p.egress.id
		if p.ingress.domain != .listener || plan.listeners[from].protocol != 'http'
			|| plan.listeners[to].protocol != 'http' || plan.listeners[to].tls.enabled
			|| plan.listener_pipelines(to).len == 0 {
			return error('invalid_http_forward:' + p.id)
		}
		if control := plan.control.listener {
			if control.id in [from, to] { return error('http_forward_control_listener:' + p.id) }
		}
		if p.transforms.len != 0 || p.policies.any(plan.policies[it.id].category !in [
			'security',
			'limits',
		]) {
			return error('unsupported_http_forward_policy:' + p.id)
		}
		edges[from] << to
	}
	mut depths := map[string]int{}
	for id, _ in edges {
		forward_depth(id, edges, mut depths, 0)!
	}
}

fn forward_depth(id string, edges map[string][]string, mut depths map[string]int, level int) !int {
	if level > 8 { return error('http_forward_depth_exceeded:' + id) }
	if depth := depths[id] {
		if depth < 0 { return error('http_forward_cycle:' + id) }
		return depth
	}
	depths[id] = -1
	mut longest := 0
	for next in edges[id] {
		depth := forward_depth(next, edges, mut depths, level + 1)! + 1
		if depth > longest { longest = depth }
	}
	if longest > 8 { return error('http_forward_depth_exceeded:' + id) }
	depths[id] = longest
	return longest
}
