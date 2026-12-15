module main

import admin
import app_bundle
import dispatch
import json2 as json
import relay
import upstream.transport
import veb

// This endpoint is management-plane only and requires the explicit header
// token. Relay credentials remain in the project, never in the UI request.
@['/admin/runtime/takeover'; post]
pub fn (mut app AdminApp) admin_takeover_control(mut ctx Context) veb.Result {
	req := admin_plane_request(ctx, '/admin/runtime/takeover')
	if app.admin_token == '' || !admin.AdminAuth.authorized(app.admin_token, transport.header_map_from_request(ctx.req), {}) {
		return admin_plane_forbidden(mut app, mut ctx, 'POST', req)
	}
	ctx.set_header(.cache_control, 'no-store')
	if ctx.req.data.len > 8192 {
		return admin_plane_json_response(mut app, mut ctx, 'POST', req, 400, '{"error":"takeover_limit"}', {})
	}
	input := json.decode[TakeoverControl](ctx.req.data) or { return admin_plane_json_response(mut app, mut ctx, 'POST', req, 400, '{"error":"invalid_json"}', {}) }
	mut owner := app.shared.relay_agent_owner(input.relay_id)
	body := owner.control_local_takeover(input) or { return admin_plane_json_response(mut app, mut ctx, 'POST', req, 409, '{"error":"takeover_control_failed_check_connection_and_remote_export"}', {}) }
	return admin_plane_json_response(mut app, mut ctx, 'POST', req, 200, body, {})
}

fn (mut app App) control_local_takeover(input TakeoverControl) !string {
	if input.action !in ['start', 'stop', 'status'] || input.route == '' || input.route.len > 128 {
		return error('takeover_invalid_control')
	}
	view := app.pipeline_dispatch_view()
	descriptor := view.plan.relays[input.relay_id] or { return error('takeover_unknown_relay') }
	if descriptor.mode != 'agent' || descriptor.options.strings['token'] == '' {
		return error('takeover_requires_authenticated_agent')
	}
	// Opening a session without a receiver would divert and fail live requests.
	if input.desktop_receiver && input.route != 'desktop/debug-control' {
		return error('desktop_takeover_route_required')
	}
	if input.action == 'start' && !input.desktop_receiver {
		mut registry := app.takeovers
		if registry.executions() > 0 { return error('takeover_local_draining') }
		mut receiver := false
		for pipeline in view.plan.pipelines {
			if pipeline.ingress.str() != 'relay:${input.relay_id}' || pipeline.egress.domain != .adapter {
				continue
			}
			adapter := view.plan.adapters[pipeline.egress.id] or { continue }
			if adapter.kind == 'debug-http' {
                if input.application_id != '' {
                    engine := adapter.engine or {return error('application_binding_mismatch')}
                    if engine.id != input.local_engine_id {return error('application_binding_mismatch')}
                    meta := app_bundle.engine_manifest(view.plan.source.config_path,engine.id)!
                    if meta.id != input.application_id {return error('application_binding_mismatch')}
                }
                receiver = true
            }
		}
		if !receiver { return error('takeover_receiver_missing') }
	}
	binding := relay.carrier_dispatch_plan(app.relay.carriers, input.relay_id, relay.WireFrame{})
	if input.action == 'start' && input.application_id != '' {
        probe_input := TakeoverControl{...input,action:'status'}
        probe_result := app.request_takeover_relay(input.relay_id,input.route,json.encode(probe_input),5000,binding)!
        probe_status := json.decode[TakeoverStatus](probe_result.body)!
        if probe_status.binding_protocol != 2 {return error('application_binding_protocol_unsupported')}
    }
 result := app.request_takeover_relay(input.relay_id, input.route, json.encode(input), 5000, binding)!
	value := json.decode[json.Any](result.body)!.as_map()
	active := value['active'] or { return error('takeover_invalid_control_response') }
	if active !is bool { return error('takeover_invalid_control_response') }
	status := json.decode[TakeoverStatus](result.body)!
    if input.action == 'start' && input.application_id != '' && (status.application_id != input.application_id || status.installation_id != input.installation_id) {return error('application_binding_protocol_unsupported')}
	if input.action != 'status' {
		app.emit('relay.takeover.control', {'relay_id': input.relay_id, 'route': input.route,
			'action': input.action, 'state': if status.active { 'active' } else { 'remote' }})
	}
	mut registry := app.takeovers
	return json.encode(TakeoverStatus{ ...status, local_in_flight: registry.executions() })
}

@['/admin/runtime/relay'; get]
pub fn (mut app AdminApp) admin_relay_diagnostics(mut ctx Context) veb.Result {
	req := admin_plane_request(ctx, '/admin/runtime/relay')
	if !app.admin_authorized(ctx) { return admin_plane_forbidden(mut app, mut ctx, 'GET', req) }
	ctx.set_header(.cache_control, 'no-store')
	return admin_plane_json_response(mut app, mut ctx, 'GET', req, 200,
		json.encode(app.shared.admin_relay_runtime_snapshot()), {'admin_endpoint': 'relay_diagnostics'})
}

// Desktop forwards only lease-scoped calls from its authenticated loopback
// Relay gateway. This endpoint dispatches on the owning application runtime.
@['/admin/runtime/takeover/execute'; post]
pub fn (mut app AdminApp) admin_takeover_execute(mut ctx Context) veb.Result {
	path := '/admin/runtime/takeover/execute'
	req := admin_plane_request(ctx, path)
	if app.admin_token == '' || !admin.AdminAuth.authorized(app.admin_token, transport.header_map_from_request(ctx.req), {}) {
		return admin_plane_forbidden(mut app, mut ctx, 'POST', req)
	}
	// AdminApp has no trusted proxies. Context.ip() also reads the socket peer
	// for buffered HTTP requests, where veb does not populate ctx.conn.
	if ctx.ip() !in ['127.0.0.1', '::1'] {
		return admin_plane_forbidden(mut app, mut ctx, 'POST', req)
	}
	if ctx.req.data.len > 2097152 {
		return admin_plane_json_response(mut app, mut ctx, 'POST', req, 413, '{"error":"takeover_request_limit"}', {})
	}
	input := json.decode[TakeoverRequest](ctx.req.data) or {
		return admin_plane_json_response(mut app, mut ctx, 'POST', req, 400, '{"error":"takeover_invalid_request"}', {})
	}
	if input.application_id == '' || input.installation_id == '' || input.local_engine_id == '' {
		return admin_plane_json_response(mut app, mut ctx, 'POST', req, 403, '{"error":"application_binding_required"}', {})
	}
	mut owner := app.shared.takeover_engine_owners[input.local_engine_id] or { app.shared }
	view := owner.pipeline_dispatch_view()
	engine := view.plan.engines[input.local_engine_id] or {
		return admin_plane_json_response(mut app, mut ctx, 'POST', req, 404, '{"error":"takeover_engine_missing"}', {})
	}
	if engine.kind != 'vjsx' {
		return admin_plane_json_response(mut app, mut ctx, 'POST', req, 403, '{"error":"takeover_engine_kind"}', {})
	}
	exchange := dispatch.http_request_exchange(dispatch.HttpIngressRequest{
		method: 'POST'
		path: path
		request_id: req.req_id
		trace_id: req.trace_id
	})
	result := owner.execute_takeover_http(view, engine.id, ctx.req.data, exchange)
	return HttpResponseRuntime.delivery_outcome(mut app.shared, mut ctx, http_ingress_request('POST',
		req.path, req.path, '', '', req.req_id, req.trace_id, req.start_ms),
		dispatch.response_outcome(result.status, result.headers, result.body), none)
}

@['/admin/runtime/takeover/receiver'; get]
pub fn (mut app AdminApp) admin_takeover_receiver(mut ctx Context) veb.Result {
	req := admin_plane_request(ctx, '/admin/runtime/takeover/receiver')
	if !app.admin_authorized(ctx) { return admin_plane_forbidden(mut app, mut ctx, 'GET', req) }
	ctx.set_header(.cache_control, 'no-store')
	return admin_plane_json_response(mut app, mut ctx, 'GET', req, 200, '{"desktop_receiver":true}', {})
}
