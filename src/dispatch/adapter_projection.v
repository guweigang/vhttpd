module dispatch

import runtime_plan

const default_welcome_html = $embed_file('welcome.html')

pub fn adapter_descriptor_from_plan(adapter runtime_plan.AdapterPlan) AdapterDescriptor {
	return AdapterDescriptor{
		id:           adapter.id
		kind:         adapter.kind
		capabilities: adapter_capabilities(adapter.kind)
		terminal:     adapter.kind in ['fixed-response', 'reject', 'relay-delivery',
			'provider-action']
	}
}

pub fn adapter_descriptors_from_plan(plan runtime_plan.RuntimePlan) map[string]AdapterDescriptor {
	mut descriptors := map[string]AdapterDescriptor{}
	for id, adapter in plan.adapters {
		descriptors[id] = adapter_descriptor_from_plan(adapter)
	}
	return descriptors
}

fn adapter_capabilities(kind string) Capabilities {
	match kind {
		'event-ingress' {
			return Capabilities{
				events: true
			}
		}
		'upload' {
			return Capabilities{
				request_response: true
				events:           true
			}
		}
		'websocket' {
			return Capabilities{
				sessions:     true
				full_duplex:  true
				multiplexing: true
			}
		}
		'mcp' {
			return Capabilities{
				request_response: true
				stream_output:    true
				sessions:         true
			}
		}
		'mcp-upstream' {
			return Capabilities{
				request_response: true
				stream_output:    true
				sessions:         true
			}
		}
		else {
			return Capabilities{
				request_response: true
			}
		}
	}
}

pub struct FixedResponsePayload {
pub:
	status       int
	content_type string
	body         string
}

pub fn resolve_fixed_response_payload(options runtime_plan.PlanOptions) FixedResponsePayload {
	status := fixed_response_status(options)
	mut content_type := (options.strings['content_type'] or { '' }).trim_space()
	preset := (options.strings['preset'] or { '' }).trim_space()
	mut body := options.strings['body'] or { '' }
	if preset == 'welcome' && body.trim_space() == '' {
		body = default_welcome_html.to_string()
		if content_type == '' {
			content_type = 'text/html; charset=utf-8'
		}
	}
	return FixedResponsePayload{
		status:       status
		content_type: content_type
		body:         body
	}
}

pub fn terminal_adapter_from_plan(adapter runtime_plan.AdapterPlan) ?EgressAdapter {
	match adapter.kind {
		'fixed-response' {
			payload := resolve_fixed_response_payload(adapter.options)
			mut headers := map[string]string{}
			if location := adapter.options.strings['location'] {
				if location.trim_space() != '' {
					headers['location'] = location
				}
			}
			if payload.content_type != '' {
				headers['content-type'] = payload.content_type
			}
			return EgressAdapter(fixed_response_adapter(adapter.id, payload.status, headers,
				payload.body))
		}
		'reject' {
			status := adapter.options.ints['status']
			return EgressAdapter(reject_adapter(adapter.id, status,
				adapter.options.strings['error'], adapter.options.strings['error_class']))
		}
		'relay-delivery' {
			return EgressAdapter(relay_delivery_adapter(adapter.id,
				adapter.options.strings['target'], adapter.options.strings['completion_mode'],
				adapter.options.ints['completion_timeout_ms'],
				relay_delivery_adapter_metadata(adapter.options)))
		}
		else {
			return none
		}
	}
}

fn relay_delivery_adapter_metadata(options runtime_plan.PlanOptions) map[string]string {
	mut metadata := if source := options.string_maps['metadata'] {
		source.clone()
	} else {
		map[string]string{}
	}
	for key in ['frame_kind', 'route', 'channel_id', 'correlation_id'] {
		value := options.strings[key] or { '' }
		if value.trim_space() != '' {
			metadata[key] = value
		}
	}
	return metadata
}

fn fixed_response_status(options runtime_plan.PlanOptions) int {
	if raw := options.strings['status'] {
		status := raw.int()
		if status > 0 {
			return status
		}
	}
	if location := options.strings['location'] {
		if location.trim_space() != '' {
			return 302
		}
	}
	return 200
}
