module main

import app_variables
import dispatch
import log
import os
import runtime_plan
import upstream.transport
import veb

struct MatchedHttpPipelineRequest {
	method            string
	path              string
	normalized_target string
	query             map[string]string
	body_on_head      string
	remote_addr       string
	req_id            string
	trace_id          string
	start_ms          i64
}

// os.real_path returns the input on POSIX errors, which could pass a prefix check.
fn static_real_path(path string) ?string {
	if path == '' || path.contains('\x00') {
		return none
	}
	$if windows {
		resolved := os.real_path(path)
		if !os.is_abs_path(resolved) {
			return none
		}
		return resolved
	} $else {
		resolved := C.realpath(&char(path.str), unsafe { nil })
		if resolved == unsafe { nil } {
			return none
		}
		defer { C.free(resolved) }
		return unsafe { cstring_to_vstring(resolved) }
	}
}

fn static_file_path(root string, target string, index_name string) ?string {
	if '..' in target.replace('\\', '/').split('/') {
		return none
	}
	real_root := static_real_path(root)?
	if target == '/' && os.is_file(real_root) {
		if app_variables.private_path(root) || app_variables.private_path(real_root) {
			return none
		}
		return real_root
	}
	mut relative := target.trim_left('/')
	if target.ends_with('/') {
		// Only a single filename can be used as a directory index.
		if index_name in ['', '.', '..'] || index_name.contains_any('/\\:') {
			return none
		}
		relative += index_name
	}
	path := os.join_path(root, relative)
	if app_variables.private_path(path) {
		return none
	}
	file := static_real_path(path)?
	prefix := real_root.trim_right(os.path_separator) + os.path_separator
	if !file.starts_with(prefix) || app_variables.private_path(file) || !os.is_file(file) {
		return none
	}
	return file
}

fn (view HttpDispatchView) try_handle_http_dispatch_plan(mut app App, mut ctx Context, plan HttpPipelineDispatchPlan, req MatchedHttpPipelineRequest, headers map[string]string) ?veb.Result {
	rule := plan.rule or { return none }
	header_name := route_required_headers_failure(rule, headers)
	if header_name != '' {
		ctx.observed_rejection = 'required_header'
		log.warn('[http] ⇠ pipeline required header failed method=${req.method.to_upper()} path=${req.path} trace_id=${req.trace_id} request_id=${req.req_id} pipeline=${rule.pipeline_id} header=${header_name}')
		mut terminal_adapter := dispatch.EgressAdapter(dispatch.reject_adapter('route/required_header',
			403, header_name, 'route_required_header'))
		return render_http_terminal_adapter(mut app, mut ctx, req.method, req.path,
			req.normalized_target, req.query, req.body_on_head, req.remote_addr, req.req_id,
			req.trace_id, req.start_ms, rule, mut terminal_adapter)
	}
	query_name := route_denied_query_failure(rule, req.query)
	if query_name != '' {
		ctx.observed_rejection = 'denied_query'
		log.warn('[http] ⇠ pipeline denied query failed method=${req.method.to_upper()} path=${req.path} trace_id=${req.trace_id} request_id=${req.req_id} pipeline=${rule.pipeline_id} query=${query_name}')
		mut terminal_adapter := dispatch.EgressAdapter(dispatch.reject_adapter('route/denied_query',
			403, query_name, 'route_denied_query'))
		return render_http_terminal_adapter(mut app, mut ctx, req.method, req.path,
			req.normalized_target, req.query, req.body_on_head, req.remote_addr, req.req_id,
			req.trace_id, req.start_ms, rule, mut terminal_adapter)
	}
	if rule.max_body_bytes > 0 && ctx.req.data.len > rule.max_body_bytes {
		ctx.observed_rejection = 'body_limit'
		log.warn('[http] ⇠ pipeline max body exceeded method=${req.method.to_upper()} path=${req.path} trace_id=${req.trace_id} request_id=${req.req_id} pipeline=${rule.pipeline_id} body_len=${ctx.req.data.len} max_body_bytes=${rule.max_body_bytes}')
		mut terminal_adapter := dispatch.EgressAdapter(dispatch.reject_adapter('route/payload_too_large',
			413, 'max_body_bytes', 'payload_too_large'))
		return render_http_terminal_adapter(mut app, mut ctx, req.method, req.path,
			req.normalized_target, req.query, req.body_on_head, req.remote_addr, req.req_id,
			req.trace_id, req.start_ms, rule, mut terminal_adapter)
	}
	if result := run_http_route_transforms(mut app, mut ctx, rule, req, view.transform_dispatch_view()) {
		return result
	}
	if rule.forward_listener != '' {
		return forward_http(mut app, mut ctx, rule.forward_listener, req, view.scheme)
	}
	if rule.status > 0 {
		mut outcome_headers := map[string]string{}
		if rule.location != '' {
			outcome_headers['location'] = rule.location
			if rule.append_request_uri && req.path.starts_with('/') && !req.path.contains_any('\r\n') {
				outcome_headers['location'] = rule.location + req.path
			}
		}
		if rule.content_type.trim_space() != '' {
			outcome_headers['content-type'] = rule.content_type
		}
		terminal_body := if rule.status in [301, 302, 307, 308] && rule.body == '' {
			'Redirecting...'
		} else {
			rule.body
		}
		mut terminal_adapter := dispatch.EgressAdapter(dispatch.fixed_response_adapter('route/status',
			rule.status, outcome_headers, terminal_body))
		log.info('[http] ⇠ pipeline terminal status=${rule.status} trace_id=${req.trace_id} pipeline=${rule.pipeline_id}')
		return render_http_terminal_adapter(mut app, mut ctx, req.method, req.path,
			req.normalized_target, req.query, req.body_on_head, req.remote_addr, req.req_id,
			req.trace_id, req.start_ms, rule, mut terminal_adapter)
	}
	if rule.executor == 'static' {
		if req.method.to_upper() !in ['GET', 'HEAD'] {
			mut terminal_adapter := dispatch.EgressAdapter(dispatch.fixed_response_adapter('route/static_method',
				405, map[string]string{}, 'Method Not Allowed'))
			return render_http_terminal_adapter(mut app, mut ctx, req.method, req.path,
				req.normalized_target, req.query, req.body_on_head, req.remote_addr, req.req_id,
				req.trace_id, req.start_ms, rule, mut terminal_adapter)
		}
		root_dir := view.pipelines.http_static_root(rule)
		target, _ := transport.normalize_request_target(plan.target)
		if file_path := static_file_path(root_dir, target, rule.static_index) {
			mut file_headers := map[string]string{}
			if rule.cache_control.trim_space() != '' {
				file_headers['cache-control'] = rule.cache_control
			}
			log.info('[http] ⇠ pipeline static file=${file_path} trace_id=${req.trace_id} pipeline=${rule.pipeline_id}')
			outcome := dispatch.file_outcome(file_path, file_headers)
			return HttpResponseRuntime.delivery_outcome(mut app, mut ctx, http_ingress_request_for_rule(req.method,
				req.path, req.path, req.body_on_head, req.remote_addr, req.req_id, req.trace_id,
				req.start_ms, rule), outcome, rule)
		}
		log.warn('[http] ⇠ pipeline static file not found path=${req.normalized_target} trace_id=${req.trace_id} pipeline=${rule.pipeline_id}')
		mut terminal_adapter := dispatch.EgressAdapter(dispatch.fixed_response_adapter('route/static_not_found',
			404, map[string]string{}, 'Not Found'))
		return render_http_terminal_adapter(mut app, mut ctx, req.method, req.path,
			req.normalized_target, req.query, req.body_on_head, req.remote_addr, req.req_id,
			req.trace_id, req.start_ms, rule, mut terminal_adapter)
	}
	if rule.executor == 'upload' {
		return handle_upload_route_on_view(mut app, mut ctx, view.transform_dispatch_view(), rule, req.method, req.normalized_target,
			req.req_id, req.trace_id, req.start_ms, req.query, req.body_on_head, req.remote_addr)
	}
	if rule.executor == 'relay-delivery' {
		adapter_id := rule.egress_ref.trim_string_left('adapter:')
		adapter_plan := view.plan.adapters[adapter_id] or {
			return HttpResponseRuntime.dispatch_error(mut app, mut ctx, http_ingress_request_for_rule(req.method,
				req.path, req.path, req.body_on_head, req.remote_addr, req.req_id, req.trace_id,
				req.start_ms, rule), 'relay_delivery_adapter_missing:${adapter_id}')
		}
		mut terminal_adapter := dispatch.terminal_adapter_from_plan(adapter_plan) or {
			return HttpResponseRuntime.dispatch_error(mut app, mut ctx, http_ingress_request_for_rule(req.method,
				req.path, req.path, req.body_on_head, req.remote_addr, req.req_id, req.trace_id,
				req.start_ms, rule), 'relay_delivery_adapter_invalid:${adapter_id}')
		}
		return render_http_terminal_adapter(mut app, mut ctx, req.method, req.path,
			req.normalized_target, req.query, req.body_on_head, req.remote_addr, req.req_id,
			req.trace_id, req.start_ms, rule, mut terminal_adapter)
	}
	if rule.executor == 'provider-action' {
		adapter_id := rule.egress_ref.trim_string_left('adapter:')
		adapter_plan := view.plan.adapters[adapter_id] or {
			return HttpResponseRuntime.dispatch_error(mut app, mut ctx, http_ingress_request_for_rule(req.method,
				req.path, req.path, req.body_on_head, req.remote_addr, req.req_id, req.trace_id,
				req.start_ms, rule), 'provider_action_adapter_missing:${adapter_id}')
		}
		payload := provider_action_payload(adapter_plan, ctx.req.data)
		ctx.begin_observed_adapter()
		resp := view.pipelines.dispatch_http_provider_action(mut app, adapter_plan, adapter_id, rule, req,
			payload)
		ctx.end_observed_adapter()
		if !resp.ok {
			return HttpResponseRuntime.dispatch_error(mut app, mut ctx, http_ingress_request_for_rule(req.method,
				req.path, req.path, req.body_on_head, req.remote_addr, req.req_id, req.trace_id,
				req.start_ms, rule), resp.error)
		}
		outcome := dispatch.response_outcome(provider_action_response_status(adapter_plan), {
			'content-type': provider_action_response_content_type(adapter_plan)
		}, resp.result)
		return HttpResponseRuntime.delivery_outcome(mut app, mut ctx, http_ingress_request_for_rule(req.method,
			req.path, req.path, req.body_on_head, req.remote_addr, req.req_id, req.trace_id,
			req.start_ms, rule), outcome, rule)
	}
	if rule.executor == 'none' {
		log.info('[http] ⇠ pipeline none (block) trace_id=${req.trace_id} pipeline=${rule.pipeline_id}')
		mut terminal_adapter := dispatch.EgressAdapter(dispatch.fixed_response_adapter('route/none',
			404, map[string]string{}, 'Not Found'))
		return render_http_terminal_adapter(mut app, mut ctx, req.method, req.path,
			req.normalized_target, req.query, req.body_on_head, req.remote_addr, req.req_id,
			req.trace_id, req.start_ms, rule, mut terminal_adapter)
	}
	return none
}

fn (rt PipelineRuntime) dispatch_http_provider_action(mut app App, adapter_plan runtime_plan.AdapterPlan, adapter_id string, rule RuntimeRouteRule, req MatchedHttpPipelineRequest, payload string) ProviderRuntimeActionResponse {
	return app.dispatch_provider_action_adapter(adapter_plan, adapter_id, payload, req.req_id,
		req.trace_id, {
			'pipeline_id': rule.pipeline_id
			'method':      req.method
			'path':        req.normalized_target
		})
}
