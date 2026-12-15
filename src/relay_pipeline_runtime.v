module main

import api.mcp.protocol as mcp_protocol
import dispatch
import net.http
import relay
import runtime_plan
import time
import ws

struct RelayPipelineDispatchOutcome {
	pipeline_id         string
	exchange_id         string
	trace_id            string
	channel_id          string
	action              string
	status              int
	body                string
	headers             map[string]string
	error               string
	error_class         string
	carrier_id          string
	response_frame_id   string
	carrier_send_ok     bool
	carrier_send_queued bool
	carrier_send_error  string
}

fn relay_pipeline_dispatch_event_fields(outcome RelayPipelineDispatchOutcome) map[string]string {
	return {
		'pipeline_id':         outcome.pipeline_id
		'exchange_id':         outcome.exchange_id
		'trace_id':            outcome.trace_id
		'channel_id':          outcome.channel_id
		'action':              outcome.action
		'status':              outcome.status.str()
		'error':               outcome.error
		'error_class':         outcome.error_class
		'carrier_id':          outcome.carrier_id
		'response_frame_id':   outcome.response_frame_id
		'carrier_send_ok':     outcome.carrier_send_ok.str()
		'carrier_send_queued': outcome.carrier_send_queued.str()
		'carrier_send_error':  outcome.carrier_send_error
	}
}

fn relay_pipeline_response_frame(outcome RelayPipelineDispatchOutcome) relay.WireFrame {
	return relay.WireFrame{
		version:       relay.wire_version
		// Application errors are returned data, not transport channel-close
        // frames. The sender must be able to drain the correlated error.
        kind: relay.WireFrameKind.data
		id:            'relay-response:${outcome.exchange_id}'
		trace_id:      outcome.trace_id
		channel_id:    outcome.channel_id
		exchange_kind: if outcome.action == 'failed' { 'error' } else { 'response' }
		metadata:      {
			'pipeline_id': outcome.pipeline_id
			'action':      outcome.action
			'status':      outcome.status.str()
			'error_class': outcome.error_class
			'response_to': outcome.exchange_id
		}
		headers:       outcome.headers.clone()
		body:          if outcome.body != '' { outcome.body } else { outcome.error }
	}
}

fn relay_frame_should_dispatch_pipeline(frame relay.WireFrame) bool {
	if relay.frame_is_pipeline_response(frame) {
		return false
	}
	return frame.kind in [.open, .data, .end, .cancel]
}

fn (mut app App) dispatch_relay_ingress_frame(relay_id string, carrier_id string, frame relay.WireFrame, created_at_ms i64) []RelayPipelineDispatchOutcome {
	view := app.pipeline_dispatch_view()
	exchanges := view.relay.ingress_exchanges(relay_id, carrier_id, frame, created_at_ms)
	if exchanges.len == 0 {
		return [
			RelayPipelineDispatchOutcome{
				trace_id:    frame.trace_id
				exchange_id: frame.id
				action:      'failed'
				channel_id: frame.channel_id
				status:      404
				error:       'relay_pipeline_not_found:${relay_id}'
				error_class: 'relay_pipeline_not_found'
			},
		]
	}
	mut outcomes := []RelayPipelineDispatchOutcome{cap: exchanges.len}
	for item in exchanges {
		mut exchange := item
		outcomes << app.dispatch_relay_pipeline_exchange_on_view(view, mut exchange)
	}
	return outcomes
}

fn (mut app App) dispatch_and_send_relay_ingress_frame(relay_id string, carrier_id string, frame relay.WireFrame, created_at_ms i64) []RelayPipelineDispatchOutcome {
	return app.dispatch_and_send_relay_ingress_owned(relay_id, carrier_id, frame, created_at_ms, relay.InboundLease{})
}

fn (mut app App) dispatch_and_send_relay_ingress_owned(relay_id string, carrier_id string, frame relay.WireFrame, created_at_ms i64, lease relay.InboundLease) []RelayPipelineDispatchOutcome {
	// DB and local execution must not block the socket reader. Their finite
	// request channels are retired by their exact inbound OPEN ownership.
	if app.relay_frame_targets_database(relay_id, carrier_id, frame, created_at_ms) {
		spawn app.dispatch_and_send_relay_ingress_frame_now(relay_id, carrier_id, frame, created_at_ms, lease)
		return []RelayPipelineDispatchOutcome{}
	}
	return app.dispatch_and_send_relay_ingress_frame_now(relay_id, carrier_id, frame, created_at_ms, relay.InboundLease{})
}

fn (mut app App) dispatch_and_send_relay_ingress_frame_now(relay_id string, carrier_id string, frame relay.WireFrame, created_at_ms i64, lease relay.InboundLease) []RelayPipelineDispatchOutcome {
	defer { app.relay.finish_inbound_delivery(lease) }
	mut carrier := ws.new_relay_carrier(app.websocket.build_relay_carrier_context(), carrier_id)
	mut outcomes := app.dispatch_relay_ingress_frame(relay_id, carrier_id, frame, created_at_ms)
	for i, outcome in outcomes {
		response_frame := relay_pipeline_response_frame(outcome)
		send_result := carrier.send(response_frame)
		outcomes[i] = relay_pipeline_outcome_with_send_result(outcome, carrier_id,
			response_frame.id, send_result)
		mut fields := relay_pipeline_dispatch_event_fields(outcomes[i])
		for key, value in relay.carrier_send_event_fields(send_result) {
			fields['carrier_${key}'] = value
		}
		app.emit('relay.pipeline.response', fields)
	}
	return outcomes
}

fn relay_pipeline_outcome_with_send_result(outcome RelayPipelineDispatchOutcome, carrier_id string, response_frame_id string, send_result relay.CarrierSendResult) RelayPipelineDispatchOutcome {
	return RelayPipelineDispatchOutcome{
		...outcome
		carrier_id:          carrier_id
		response_frame_id:   response_frame_id
		carrier_send_ok:     send_result.ok
		carrier_send_queued: send_result.queued
		carrier_send_error:  send_result.error
	}
}

fn (mut app App) dispatch_relay_pipeline_exchange(mut exchange dispatch.Exchange) RelayPipelineDispatchOutcome {
	return app.dispatch_relay_pipeline_exchange_on_view(app.pipeline_dispatch_view(), mut exchange)
}

fn (mut app App) dispatch_relay_pipeline_exchange_on_view(view PipelineDispatchView, mut exchange dispatch.Exchange) RelayPipelineDispatchOutcome {
	pipeline := view.plan.pipeline(exchange.pipeline) or {
		return relay_pipeline_failure(exchange, 404, 'relay_pipeline_unknown:${exchange.pipeline}',
			'relay_pipeline_unknown')
	}
	mut services := app_dispatch_services(mut app, exchange.identity.trace_id)
	transform_result := app.run_transform_refs_on_view(view.transform_dispatch_view(), pipeline.transforms.map(it.str()), mut services, mut
		exchange) or {
		return relay_pipeline_failure(exchange, 500, err.msg(), 'relay_transform_failed')
	}
	if transform_result.halted {
		return relay_pipeline_transform_action(exchange, transform_result)
	}
	if pipeline.egress.domain == .adapter {
		return app.dispatch_relay_pipeline_adapter_egress_on_view(view, pipeline.egress.id, mut services,
			exchange)
	}
	return relay_pipeline_terminal_outcome(exchange, pipeline.egress.str())
}

fn (mut app App) dispatch_relay_pipeline_adapter_egress(adapter_id string, mut services dispatch.RuntimeServices, exchange dispatch.Exchange) RelayPipelineDispatchOutcome {
	return app.dispatch_relay_pipeline_adapter_egress_on_view(app.pipeline_dispatch_view(), adapter_id, mut services, exchange)
}

fn (mut app App) dispatch_relay_pipeline_adapter_egress_on_view(view PipelineDispatchView, adapter_id string, mut services dispatch.RuntimeServices, exchange dispatch.Exchange) RelayPipelineDispatchOutcome {
	adapter_plan := view.plan.adapters[adapter_id] or {
		return relay_pipeline_failure(exchange, 404, 'relay_adapter_unknown:${adapter_id}',
			'relay_adapter_unknown')
	}
	if adapter_plan.kind == 'debug-control' {
		return app.dispatch_takeover_control(view, adapter_plan, exchange)
	}
	if adapter_plan.kind == 'debug-http' {
		return app.dispatch_takeover_http(view, adapter_plan, exchange)
	}
	if adapter_plan.kind == 'db-resource' {
		return app.dispatch_relay_database(view, adapter_plan, exchange)
	}
	if adapter_plan.kind == 'provider-action' {
		return app.dispatch_relay_provider_action_adapter(adapter_plan, adapter_id, exchange)
	}
	if adapter_plan.kind == 'mcp' {
		return app.dispatch_relay_mcp_adapter(adapter_plan, adapter_id, exchange)
	}
	if adapter_plan.kind == 'mcp-upstream' {
		return app.dispatch_relay_mcp_upstream_adapter(adapter_plan, adapter_id, exchange)
	}
	mut adapter := dispatch.terminal_adapter_from_plan(adapter_plan) or {
		return relay_pipeline_failure(exchange, 501,
			'relay_pipeline_egress_unsupported:adapter:${adapter_id}',
			'relay_pipeline_egress_unsupported')
	}
	delivery := adapter.deliver(mut services, exchange) or {
		return relay_pipeline_failure(exchange, 500, err.msg(), 'relay_adapter_failed')
	}
	return relay_pipeline_outcome_from_delivery(exchange, delivery)
}

fn (mut app App) dispatch_relay_mcp_adapter(_adapter_plan runtime_plan.AdapterPlan, _adapter_id string, exchange dispatch.Exchange) RelayPipelineDispatchOutcome {
	body := relay_pipeline_exchange_body(exchange)
	mut headers := exchange.headers.clone()
	protocol_version := headers['mcp-protocol-version'] or {
		mcp_protocol.Session.default_protocol_version()
	}
	session_id := headers['mcp-session-id'] or { exchange.metadata['mcp_session_id'] or { '' } }
	method := exchange.metadata['http_method'] or { 'POST' }
	path := exchange.metadata['path'] or { '/mcp' }
	req := app.kernel_mcp_dispatch_request(method, path, headers, protocol_version, body,
		exchange.metadata['remote_addr'] or { '' }, exchange.identity.request_id,
		exchange.identity.trace_id, session_id,
		app.protocols.mcp.client_capabilities_for_request(session_id, body))
	route := app.mcp_dispatch_route(session_id) or {
		return relay_pipeline_failure(exchange, 500, err.msg(), 'relay_mcp_dispatch_failed')
	}
	outcome := app.kernel_dispatch_mcp_handled_on_route(req, route) or {
		return relay_pipeline_failure(exchange, 500, err.msg(), 'relay_mcp_dispatch_failed')
	}
	resp := outcome.response
	mut response_headers := resp.headers.clone()
	response_session_id := McpRuntime.complete_dispatch_session(mut app.protocols.mcp, req, resp, route) or {
		return relay_pipeline_failure(exchange, 409, err.msg(), 'relay_mcp_session_changed')
	}
	if response_session_id != '' {
		response_headers['mcp-session-id'] = response_session_id
	}
	for raw_message in resp.messages {
		if response_session_id == '' { continue }
		queued := McpRuntime.queue_message_for_dispatch(mut app, response_session_id, raw_message, route)
		if queued.error {
			return relay_pipeline_failure(exchange, 409, 'Sampling capability required', queued.error_class)
		}
	}
	if resp.protocol_version != '' {
		response_headers['mcp-protocol-version'] = resp.protocol_version
	} else if protocol_version != '' {
		response_headers['mcp-protocol-version'] = protocol_version
	}
	if resp.error != '' {
		return relay_pipeline_success_with_body(exchange, 'response', if resp.status > 0 {
			resp.status
		} else {
			500
		}, if resp.body != '' { resp.body } else { resp.error }, response_headers)
	}
	return relay_pipeline_success_with_body(exchange, 'response', if resp.status > 0 {
		resp.status
	} else {
		200
	}, resp.body, response_headers)
}

fn (mut app App) dispatch_relay_mcp_upstream_adapter(adapter_plan runtime_plan.AdapterPlan, adapter_id string, exchange dispatch.Exchange) RelayPipelineDispatchOutcome {
	_ = app
	target_url := adapter_plan.options.strings['url'].trim_space()
	if target_url == '' {
		return relay_pipeline_failure(exchange, 500, 'mcp_upstream_missing_url:${adapter_id}',
			'mcp_upstream_missing_url')
	}
	method := exchange.metadata['http_method'] or { 'POST' }
	body := relay_pipeline_exchange_body(exchange)
	mut header := http.new_header()
	for name, value in exchange.headers {
		if name.to_lower() in ['host', 'content-length'] {
			continue
		}
		header.add_custom(name, value) or {}
	}
	resp := http.fetch(http.FetchConfig{
		url:    target_url
		method: mcp_upstream_http_method(method)
		header: header
		data:   body
		read_timeout: i64(if timeout := adapter_plan.options.ints['timeout_ms'] { if timeout > 0 && timeout <= 120000 { timeout } else { 30000 } } else { 30000 }) * time.millisecond
		allow_redirect: false
		max_retries: 1
	}) or {
		return relay_pipeline_failure(exchange, 502, 'mcp_upstream_fetch_failed', 'mcp_upstream_fetch_failed')
	}
	mut response_headers := map[string]string{}
	for key in resp.header.keys() {
		response_headers[key.to_lower()] = resp.header.get_custom(key) or { '' }
	}
	return relay_pipeline_success_with_body(exchange, 'response', resp.status_code, resp.body,
		response_headers)
}

fn mcp_upstream_http_method(method string) http.Method {
	return match method.trim_space().to_upper() {
		'POST' { .post }
		'PUT' { .put }
		'PATCH' { .patch }
		'DELETE' { .delete }
		'HEAD' { .head }
		'OPTIONS' { .options }
		else { .get }
	}
}

fn (mut app App) dispatch_relay_provider_action_adapter(adapter_plan runtime_plan.AdapterPlan, adapter_id string, exchange dispatch.Exchange) RelayPipelineDispatchOutcome {
	payload := provider_action_payload(adapter_plan, relay_pipeline_exchange_body(exchange))
	resp := app.dispatch_provider_action_adapter(adapter_plan, adapter_id, payload,
		exchange.identity.request_id, exchange.identity.trace_id, {
			'pipeline_id': exchange.pipeline
			'ingress':     exchange.ingress
			'exchange_id': exchange.identity.id
			'channel_id':  exchange.metadata['channel_id'] or { '' }
		})
	if !resp.ok {
		return relay_pipeline_failure(exchange, 500, resp.error, 'relay_provider_action_failed')
	}
	return relay_pipeline_success_with_body(exchange, 'response',
		provider_action_response_status(adapter_plan), resp.result, {
			'content-type': provider_action_response_content_type(adapter_plan)
		})
}

fn relay_pipeline_terminal_outcome(exchange dispatch.Exchange, egress string) RelayPipelineDispatchOutcome {
	match egress {
		'terminal:ack' {
			return relay_pipeline_outcome_from_delivery(exchange, dispatch.accepted_event_outcome({
				'action': 'accepted'
			}))
		}
		'terminal:response' {
			return relay_pipeline_outcome_from_delivery(exchange, dispatch.response_outcome(200,
				map[string]string{}, relay_pipeline_exchange_body(exchange)))
		}
		'terminal:reject' {
			return relay_pipeline_outcome_from_delivery(exchange, dispatch.delivery_failure_outcome(403,
				'rejected', 'relay_terminal_reject'))
		}
		else {
			return relay_pipeline_failure(exchange, 501,
				'relay_pipeline_egress_unsupported:${egress}', 'relay_pipeline_egress_unsupported')
		}
	}
}

fn relay_pipeline_outcome_from_delivery(exchange dispatch.Exchange, delivery dispatch.DeliveryOutcome) RelayPipelineDispatchOutcome {
	match delivery.kind {
		.response {
			return relay_pipeline_success_with_body(exchange, 'response', if delivery.status > 0 {
				delivery.status
			} else {
				200
			}, delivery.body, delivery.headers)
		}
		.accepted_event {
			return relay_pipeline_success_with_body(exchange, 'accepted', if delivery.status > 0 {
				delivery.status
			} else {
				202
			}, delivery.metadata['body'] or { '' }, map[string]string{})
		}
		.failure {
			return relay_pipeline_failure(exchange, if delivery.status > 0 {
				delivery.status
			} else {
				500
			}, delivery.error, delivery.error_class)
		}
		else {
			return relay_pipeline_failure(exchange, 501,
				'relay_delivery_kind_unsupported:${delivery.kind}',
				'relay_delivery_kind_unsupported')
		}
	}
}

fn relay_pipeline_exchange_body(exchange dispatch.Exchange) string {
	match exchange.payload {
		dispatch.RequestPayload { return exchange.payload.body }
		dispatch.ResponsePayload { return exchange.payload.body }
		dispatch.EventPayload { return exchange.payload.data }
		dispatch.StreamPayload { return exchange.payload.chunk }
		dispatch.SessionPayload { return exchange.payload.message }
		dispatch.ErrorPayload { return exchange.payload.message }
		dispatch.EmptyPayload { return '' }
	}
}

fn relay_pipeline_transform_action(exchange dispatch.Exchange, result TransformPipelineResult) RelayPipelineDispatchOutcome {
	action := result.action
	match action.kind {
		.respond {
			return relay_pipeline_success(exchange, 'response', if action.status > 0 {
				action.status
			} else {
				200
			})
		}
		.reject {
			return relay_pipeline_failure(exchange, if action.status > 0 {
				action.status
			} else {
				403
			}, action.error, if action.error_class != '' {
				action.error_class
			} else {
				'relay_transform_rejected'
			})
		}
		.drop {
			return relay_pipeline_success(exchange, 'dropped', 204)
		}
		else {
			return relay_pipeline_failure(exchange, 501,
				'relay_transform_action_unsupported:${action.kind}',
				'relay_transform_action_unsupported')
		}
	}
}

fn relay_pipeline_success(exchange dispatch.Exchange, action string, status int) RelayPipelineDispatchOutcome {
	return relay_pipeline_success_with_body(exchange, action, status, action, map[string]string{})
}

fn relay_pipeline_success_with_body(exchange dispatch.Exchange, action string, status int, body string, headers map[string]string) RelayPipelineDispatchOutcome {
	return RelayPipelineDispatchOutcome{
		pipeline_id: exchange.pipeline
		exchange_id: exchange.identity.id
		trace_id:    exchange.identity.trace_id
		channel_id:  exchange.metadata['channel_id'] or { '' }
		action:      action
		status:      status
		body:        body
		headers:     headers.clone()
	}
}

fn relay_pipeline_failure(exchange dispatch.Exchange, status int, error string, error_class string) RelayPipelineDispatchOutcome {
	return RelayPipelineDispatchOutcome{
		pipeline_id: exchange.pipeline
		exchange_id: exchange.identity.id
		trace_id:    exchange.identity.trace_id
		channel_id:  exchange.metadata['channel_id'] or { '' }
		action:      'failed'
		status:      status
		body:        error
		error:       error
		error_class: error_class
	}
}
