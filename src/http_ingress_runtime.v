module main

import dispatch
import executor
import log
import time
import upstream.transport
import veb

struct HttpIngressRuntime {}

struct HttpRouteRequest {
	method string
	path   string
	target string
}

fn HttpRouteRequest.from_context(ctx Context, method string, path string) HttpRouteRequest {
	target := if ctx.req.url == '' { path } else { ctx.req.url }
	if method == 'GET' {
		log.info('[http] route proxy_get path=${path} url=${ctx.req.url}')
	} else if method == 'POST' {
		log.info('[http] route proxy_post path=${path} url=${ctx.req.url} body_len=${ctx.req.data.len}')
	}
	return HttpRouteRequest{
		method: method
		path:   path
		target: target
	}
}

fn HttpIngressRuntime.route(mut app App, mut ctx Context, method string, path string) veb.Result {
	req := HttpRouteRequest.from_context(ctx, method, path)
	// Upgrade sessions have their own WebSocket metrics. Ordinary HTTP responses
	// are observed once around routing, including cache hits and early failures.
	started := time.sys_mono_now()
	observe := !is_websocket_upgrade(ctx.req)
	observation_id := 'http-${time.now().unix_micro()}'
	if observe { ctx.set_custom_header('x-vhttpd-observation-id', observation_id) or {} }
	if observe { ctx.observed_timing = &executor.HttpRequestTiming{} }
	defer { if observe { app.complete_http_observation(ctx, started, observation_id) } }
	view := app.http_dispatch_view()
	if !observe {
		return HttpIngressRuntime.handle_on_view(mut app, mut ctx, method, req.target, '', view)
	}
	if result := app.protocols.try_route_http(mut app, mut ctx, req.method, req.target, view) {
		return result
	}
	return HttpIngressRuntime.handle_on_view(mut app, mut ctx, req.method, req.target, '', view)
}

fn HttpIngressRuntime.no_logic_executor_response(mut app App, mut ctx Context, method string, target string) veb.Result {
	start_ms := time.now().unix_milli()
	req_id := resolve_request_id(ctx, target)
	trace_id := resolve_trace_id(ctx, target)
	remote_addr := if isnil(ctx.conn) { '' } else { ctx.conn.peer_ip() or { '' } }
	return HttpResponseRuntime.delivery_outcome(mut app, mut ctx, http_ingress_request(method,
		target, target, '', remote_addr, req_id, trace_id, start_ms), dispatch.response_outcome(404,
		map[string]string{}, 'Not Found'), none)
}

fn proxy_worker_response(mut app App, mut ctx Context, method string, path string, body_on_head string) veb.Result {
	return HttpIngressRuntime.handle(mut app, mut ctx, method, path, body_on_head)
}

fn HttpIngressRuntime.handle(mut app App, mut ctx Context, method string, path string, body_on_head string) veb.Result {
	return HttpIngressRuntime.handle_on_view(mut app, mut ctx, method, path, body_on_head, app.http_dispatch_view())
}

fn HttpIngressRuntime.handle_on_view(mut app App, mut ctx Context, method string, path string, body_on_head string, view HttpDispatchView) veb.Result {
	start_ms := time.now().unix_milli()
	if is_websocket_upgrade(ctx.req) && !view.matches_proxy(ctx, method, path) {
		return proxy_worker_websocket(mut app, mut ctx, method, path)
	}
	apply_data_plane_scheme(mut ctx, view.scheme)
	remote_addr := if isnil(ctx.conn) { '' } else { ctx.conn.peer_ip() or { '' } }
	req_id := resolve_request_id(ctx, path)
	trace_id := resolve_trace_id(ctx, path)
	ctx.observed_request_id = req_id
	ctx.observed_trace_id = trace_id

	request_path, query_string := transport.normalize_request_target(path)
	normalized_target := transport.normalize_path(request_path)
	query := transport.parse_query_map(query_string)
	headers := transport.header_map_from_request(ctx.req)

	if method.to_upper() in ['GET', 'HEAD'] {
		if location := view.pipelines.http_directory_slash_redirect(normalized_target, query_string) {
			log.info('[http] ⇠ directory slash redirect location=${location} trace_id=${trace_id}')
			return HttpResponseRuntime.delivery_outcome(mut app, mut ctx, http_ingress_request(method,
				path, path, body_on_head, remote_addr, req_id, trace_id, start_ms), dispatch.response_outcome(301, {
				'location': location
			}, 'Redirecting to ${location}'), none)
		}
	}

	// 1. Match the compiled RuntimePlan pipeline for this HTTP exchange.
	matched_rule := view.pipelines.match_http_request(HttpPipelineMatchRequest{
		method:            method
		normalized_target: normalized_target
		query:             query
		headers:           headers
		body:              ctx.req.data
		remote_addr:       remote_addr
		req_id:            req_id
		trace_id:          trace_id
		start_ms:          start_ms
	})
	dispatch_plan := view.pipelines.http_dispatch_plan(matched_rule, path)
	ctx.observed_pipeline = dispatch_plan.pipeline_id
	if result := prepare_proxy_upload(mut ctx, dispatch_plan.rule, view.plan.engines[dispatch_plan.executor].kind == 'proxy') {
		return result
	}

	if result := view.try_handle_http_dispatch_plan(mut app, mut ctx, dispatch_plan,
		MatchedHttpPipelineRequest{
			method:            method
			path:              path
			normalized_target: normalized_target
			query:             query
			body_on_head:      body_on_head
			remote_addr:       remote_addr
			req_id:            req_id
			trace_id:          trace_id
			start_ms:          start_ms
		}, headers)
	{
		return result
	}

	ingress_req := view.pipelines.http_ingress_request(method, path, dispatch_plan, body_on_head,
		remote_addr, req_id, trace_id, start_ms)
	mut engine_selection := view.engines.dispatch_selection(dispatch_plan.executor)
	selected := engine_selection.state.logic_executor
	if selected is executor.ProxyExecutor {
		// Never fall back to a proxy or allow /dispatch to synthesize a proxy request.
		if dispatch_plan.executor == '' || view.plan.engines[dispatch_plan.executor].kind != 'proxy'
			|| path != ctx.req.url || method != ctx.req.method.str() {
			return HttpIngressRuntime.no_logic_executor_response(mut app, mut ctx, method, path)
		}
		if ctx.req.header.contains(.upgrade) {
			return proxy_upgrade(mut app, mut ctx, selected, view.pipelines.http_logic_dispatch_request(method,
				path, dispatch_plan, ctx.req, ctx.ip(), trace_id, req_id))
		}
	}
	if cached_hit := view.pipelines.http_response_cache_hit(mut app.transport.cache, dispatch_plan,
		method, ctx.req) {
		return HttpResponseRuntime.cache_hit(mut app, mut ctx, ingress_req, cached_hit)
	}
	has_executor := view.engines.has_http_logic_executor()
	if !has_executor && engine_selection.executor_kind() != 'proxy' {
		return HttpIngressRuntime.no_logic_executor_response(mut app, mut ctx, method, path)
	}

	log.info('[http] ⇢ dispatch method=${method.to_upper()} path=${path} target=${dispatch_plan.target} trace_id=${trace_id} request_id=${req_id} pipeline=${dispatch_plan.pipeline_id} body_len=${ctx.req.data.len} executor=${engine_selection.executor_kind()} pool=${engine_selection.pool}')
	if engine_selection.should_try_primary_stream_dispatch() {
		if result := HttpStreamRuntime.via_dispatch(mut app, mut ctx, engine_selection, method, dispatch_plan.target,
			req_id, trace_id, remote_addr)
		{
			return result
		}
	}
	mut facade := app.as_facade()
	peer := if engine_selection.executor_kind() == 'proxy' { ctx.ip() } else { remote_addr }
	base_dispatch_req := view.pipelines.http_logic_dispatch_request(method, path, dispatch_plan, ctx.req,
		peer, trace_id, req_id)
	mut proxy_stream := ?&ProxyStream(none)
	mut reader := ?&executor.ProxyResponse(none)
	if selected is executor.ProxyExecutor {
		stream := &ProxyStream{ ctx: ctx, rule: dispatch_plan.rule }
		proxy_stream = stream
		reader = executor.new_proxy_response(stream)
	}
	dispatch_req := executor.HttpLogicDispatchRequest{
		...base_dispatch_req
		timing:         ctx.observed_timing
		proxy_response: reader
	}
	mut outcome := engine_selection.dispatch_http(mut facade, dispatch_req) or {
		return HttpResponseRuntime.dispatch_error(mut app, mut ctx, ingress_req, err.msg())
	}
	if mut stream := proxy_stream {
		if stream.conn != none {
			stream.finish(outcome.response.status in 200 .. 300)
			return veb.no_result()
		}
		if method == 'HEAD' {
			if length := outcome.response.headers['content-length'] {
				ctx.res.header.set(.content_length, length)
			}
		}
	}
	return HttpResponseRuntime.render(mut app, mut ctx, ingress_req, mut outcome, dispatch_plan, view.pipelines)
}

fn apply_data_plane_scheme(mut ctx Context, scheme string) {
	normalized := if scheme.trim_space() == 'https' { 'https' } else { 'http' }
	ctx.req.header.set(.x_forwarded_proto, normalized)
	ctx.req.header.set_custom('X-Scheme', normalized) or {}
}
