module main

import dispatch
import netmatch
import json2 as json
import upstream.transport
import veb

struct ExplainRequest {
	listener   string
	method     string
	target     string
	host       string
	headers    map[string]string
	body_bytes int
	client_ip  string
}

// Only identifiers and condition names leave the matcher. Never echo header
// values, query strings, configured secrets, response bodies or upstream URLs.
struct ExplainStep {
	listener   string
	pipeline   string
	result     string
	egress     string
	engine     string
	kind       string
	policies   []string
	transforms []string
	field      string
	status     int
}

struct ExplainResult {
	outcome string
	steps   []ExplainStep
}

fn (r &ActiveRuntimeRegistry) explain_entry(id string) ?&App {
	r.mu.@lock()
	defer { r.mu.unlock() }
	for i, cfg in r.cfgs {
		if cfg.plan_listener_id == id && cfg.serve_data_plane && cfg.plan.listeners[id].protocol == 'http' {
			return r.apps[i]
		}
	}
	return none
}

fn explain_http(input ExplainRequest) !ExplainResult {
	if input.listener == '' || input.method !in ['GET', 'POST', 'PUT', 'PATCH', 'DELETE', 'HEAD',
		'OPTIONS']
		|| !input.target.starts_with('/') || input.target.contains_any('\r\n# ')
		|| input.host.contains_any('\r\n ') || input.client_ip.contains_any('\r\n ')
		|| input.body_bytes < 0 || input.headers.len > 64 {
		return error('invalid_request')
	}
	mut headers := dispatch.normalized_header_map(input.headers)
	for name, value in headers {
		if name == '' || name.contains_any(': \r\n\t') || value.contains_any('\r\n') || name == 'host' {
			return error('invalid_header')
		}
	}
	if headers.len != input.headers.len { return error('duplicate_header') }
	headers['host'] = input.host
	path, raw_query := transport.normalize_request_target(input.target)
	normalized := transport.normalize_path(path)
	query := transport.parse_query_map(raw_query)
	registry := unsafe { &g_active_runtime_registry }
	mut owner := registry.explain_entry(input.listener) or { return error('unknown_http_listener') }
	mut steps := []ExplainStep{}
	mut listener := input.listener
	mut scheme := ''
	mut facts := netmatch.Facts{}
	for depth in 0 .. 9 {
		view := owner.http_dispatch_view()
		if depth == 0 {
			listener_plan := view.plan.listeners[listener]
			facts = netmatch.Facts{ source: listener_plan.trust.resolve(input.client_ip, [headers['x-forwarded-for']]) }
			if listener_plan.source_enabled {
				for key in headers.keys() {
					if source_identity_header(key) { headers.delete(key) }
				}
				if facts.source.ip != '' { headers['x-forwarded-for'] = facts.source.ip }
			}
		}
		if depth == 0 { scheme = if view.scheme == 'https' { 'https' } else { 'http' } }
		headers['x-forwarded-proto'] = scheme
		headers['x-scheme'] = scheme
		mut next := ''
		for rule in view.pipelines.http.rules {
			mut result := rule.http_conditions(input.method, normalized, query, headers, input.host)
			if result == .matched && !isnil(rule.network) {
				result = dispatch.network_result(rule.network, input.host, mut facts)
			}
			if result != .matched {
				steps << ExplainStep{ listener: listener, pipeline: rule.pipeline_id, result: result.str() }
				continue
			}
			header := route_required_headers_failure(rule, headers)
			denied := route_denied_query_failure(rule, query)
			too_large := rule.max_body_bytes > 0 && input.body_bytes > rule.max_body_bytes
			outcome := if header != '' {
				'required_header'
			} else if denied != '' {
				'denied_query'
			} else if too_large {
				'body_limit'
			} else if rule.forward_listener != '' {
				'forward'
			} else {
				'matched'
			}
			steps << ExplainStep{
				listener:   listener
				pipeline:   rule.pipeline_id
				result:     outcome
				egress:     rule.egress_ref
				engine:     rule.engine_id
				kind:       view.plan.engines[rule.engine_id].kind
				policies:   rule.policy_refs
				transforms: rule.transform_refs
				field:      if header != '' { header } else { denied }
				status:     if header != '' || denied != '' {
					403
				} else if too_large {
					413
				} else if rule.transform_refs.len == 0 {
					rule.status
				} else {
					0
				}
			}
			if outcome != 'forward' { return ExplainResult{ outcome: outcome, steps: steps } }
			next = rule.forward_listener
			break
		}
		if next == '' { return ExplainResult{ outcome: 'no_match', steps: steps } }
		if depth == 8 { return ExplainResult{ outcome: 'depth_limit', steps: steps } }
		if depth == 0 {
			for key in headers.keys() {
				if replace_forwarded_header(key) { headers.delete(key) }
			}
			headers['x-forwarded-host'] = input.host
			if facts.source.ip != '' { headers['x-forwarded-for'] = facts.source.ip }
		}
		owner = owner.lifecycle.forward_targets[next] or {
			return ExplainResult{ outcome: 'unavailable', steps: steps }
		}
		listener = next
	}
	return error('depth_limit')
}

@['/admin/http/explain'; post]
pub fn (mut app AdminApp) admin_http_explain(mut ctx Context) veb.Result {
	browser_auth_headers(mut ctx)
	if !app.admin_authorized(ctx) {
		ctx.res.set_status(.forbidden)
		return ctx.json({
			'error': 'forbidden'
		})
	}
	if ctx.req.data.len > 32768 {
		ctx.res.set_status(.request_entity_too_large)
		return ctx.json({
			'error': 'request_too_large'
		})
	}
	input := json.decode[ExplainRequest](ctx.req.data) or {
		ctx.res.set_status(.bad_request)
		return ctx.json({
			'error': 'invalid_request'
		})
	}
	result := explain_http(input) or {
		ctx.res.set_status(.bad_request)
		return ctx.json({
			'error': err.msg()
		})
	}
	return ctx.json(result)
}
