module dispatch

import runtime_plan
import regex
import netmatch

pub fn ingress_descriptor_from_listener_plan(listener runtime_plan.ListenerPlan) IngressDescriptor {
	return IngressDescriptor{
		id:           'listener:${listener.id}'
		capabilities: listener_capabilities(listener.protocol)
	}
}

pub fn ingress_descriptor_from_relay_plan(relay runtime_plan.RelayPlan) IngressDescriptor {
	return IngressDescriptor{
		id:           'relay:${relay.id}'
		capabilities: relay_capabilities(relay.carrier)
	}
}

pub fn ingress_descriptor_from_provider_plan(provider runtime_plan.ProviderPlan) IngressDescriptor {
	return IngressDescriptor{
		id:           'provider:${provider.id}'
		capabilities: provider_capabilities(provider.id)
	}
}

pub fn ingress_descriptors_from_plan(plan runtime_plan.RuntimePlan) map[string]IngressDescriptor {
	mut descriptors := map[string]IngressDescriptor{}
	for id, listener in plan.listeners {
		descriptors['listener:${id}'] = ingress_descriptor_from_listener_plan(listener)
	}
	for id, relay in plan.relays {
		descriptors['relay:${id}'] = ingress_descriptor_from_relay_plan(relay)
	}
	for id, provider in plan.providers {
		descriptors['provider:${id}'] = ingress_descriptor_from_provider_plan(provider)
	}
	for id, adapter in adapter_descriptors_from_plan(plan) {
		if adapter.kind == 'event-ingress' {
			descriptors['adapter:${id}'] = IngressDescriptor{
				id:           'adapter:${id}'
				capabilities: adapter.capabilities
			}
		}
	}
	return descriptors
}

pub fn transform_descriptor_from_plan(transform runtime_plan.TransformPlan) TransformDescriptor {
	return TransformDescriptor{
		id:           transform.id
		kind:         transform.kind
		handler:      transform.handler
		capabilities: transform_capabilities(transform.kind)
	}
}

pub fn transform_descriptors_from_plan(plan runtime_plan.RuntimePlan) map[string]TransformDescriptor {
	mut descriptors := map[string]TransformDescriptor{}
	for id, transform in plan.transforms {
		descriptors[id] = transform_descriptor_from_plan(transform)
	}
	return descriptors
}

pub fn terminal_descriptor(id string) ?TerminalDescriptor {
	match id {
		'ack' {
			return TerminalDescriptor{
				id:           id
				capabilities: Capabilities{
					events: true
				}
			}
		}
		'response', 'reject' {
			return TerminalDescriptor{
				id:           id
				capabilities: Capabilities{
					request_response: true
				}
			}
		}
		else {
			return none
		}
	}
}

pub fn pipeline_descriptor_from_plan(pipeline runtime_plan.PipelinePlan) PipelineDescriptor {
	return PipelineDescriptor{
		id:         pipeline.id
		group:      pipeline.group
		ingress:    pipeline.ingress.str()
		transforms: pipeline.transforms.map(it.str())
		policies:   pipeline.policies.map(it.str())
		egress:     pipeline.egress.str()
	}
}

pub fn pipeline_descriptor_from_plan_with_adapters(pipeline runtime_plan.PipelinePlan, adapters map[string]AdapterDescriptor) PipelineDescriptor {
	mut descriptor := pipeline_descriptor_from_plan(pipeline)
	match pipeline.egress.domain {
		.adapter {
			if adapter := adapters[pipeline.egress.id] {
				descriptor = PipelineDescriptor{
					...descriptor
					required: adapter.capabilities
				}
			}
		}
		.terminal {
			if terminal := terminal_descriptor(pipeline.egress.id) {
				descriptor = PipelineDescriptor{
					...descriptor
					required: terminal.capabilities
				}
			}
		}
		else {}
	}

	return descriptor
}

pub fn pipeline_descriptor_from_plan_with_runtime_descriptors(pipeline runtime_plan.PipelinePlan, adapters map[string]AdapterDescriptor, transforms map[string]TransformDescriptor) PipelineDescriptor {
	_ = transforms
	descriptor := pipeline_descriptor_from_plan_with_adapters(pipeline, adapters)
	return PipelineDescriptor{
		...descriptor
	}
}

pub fn pipeline_capability_errors_from_plan(plan runtime_plan.RuntimePlan) []string {
	return pipeline_capability_issues_from_plan(plan).map(it.message())
}

pub fn pipeline_capability_diagnostics_from_plan(plan runtime_plan.RuntimePlan) []runtime_plan.PlanDiagnostic {
	return pipeline_capability_issues_to_diagnostics(pipeline_capability_issues_from_plan(plan))
}

pub fn pipeline_capability_issues_to_diagnostics(issues []PipelineCapabilityIssue) []runtime_plan.PlanDiagnostic {
	return issues.map(runtime_plan.PlanDiagnostic{
		severity: 'warning'
		code:     it.code
		path:     'pipelines.${it.pipeline}'
		message:  it.message()
	})
}

pub fn pipeline_capability_issues_from_plan(plan runtime_plan.RuntimePlan) []PipelineCapabilityIssue {
	adapters := adapter_descriptors_from_plan(plan)
	transforms := transform_descriptors_from_plan(plan)
	ingresses := ingress_descriptors_from_plan(plan)
	mut issues := []PipelineCapabilityIssue{}
	for pipeline in plan.pipelines {
		if pipeline.ingress.domain !in [.listener, .adapter, .relay, .provider] {
			continue
		}
		ingress := ingresses[pipeline.ingress.str()] or { continue }
		descriptor := pipeline_descriptor_from_plan_with_runtime_descriptors(pipeline, adapters,
			transforms)
		issues << pipeline_capability_issues(descriptor, ingress)
		issues << pipeline_transform_capability_issues(pipeline, ingress, transforms)
	}
	return issues
}

pub fn pipeline_transform_capability_errors(pipeline runtime_plan.PipelinePlan, ingress IngressDescriptor, transforms map[string]TransformDescriptor) []string {
	return pipeline_transform_capability_issues(pipeline, ingress, transforms).map(it.message())
}

pub fn pipeline_transform_capability_issues(pipeline runtime_plan.PipelinePlan, ingress IngressDescriptor, transforms map[string]TransformDescriptor) []PipelineCapabilityIssue {
	mut issues := []PipelineCapabilityIssue{}
	for reference in pipeline.transforms {
		if reference.domain != .transform {
			continue
		}
		transform := transforms[reference.id] or { continue }
		for missing in missing_capabilities(transform.capabilities, ingress.capabilities) {
			issues << PipelineCapabilityIssue{
				code:       'pipeline_transform_capability_mismatch'
				pipeline:   pipeline.id
				ingress:    ingress.id
				transform:  reference.id
				capability: missing
			}
		}
	}
	return issues
}

fn transform_capabilities(kind string) Capabilities {
	match kind.trim_space().to_lower() {
		'native', 'vjsx' {
			return Capabilities{
				request_response: true
				events:           true
			}
		}
		else {
			return Capabilities{
				request_response: true
			}
		}
	}
}

fn listener_capabilities(protocol string) Capabilities {
	match protocol.trim_space().to_lower() {
		'', 'http', 'https' {
			return Capabilities{
				request_response: true
				events:           true
				stream_output:    true
			}
		}
		'websocket', 'ws', 'wss' {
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
		else {
			return Capabilities{
				request_response: true
			}
		}
	}
}

fn relay_capabilities(carrier string) Capabilities {
	match carrier.trim_space().to_lower() {
		'', 'websocket', 'ws', 'wss' {
			return Capabilities{
				request_response: true
				events:           true
				stream_input:     true
				stream_output:    true
				full_duplex:      true
				sessions:         true
				multiplexing:     true
				cancellation:     true
				backpressure:     true
			}
		}
		else {
			return Capabilities{
				request_response: true
				events:           true
			}
		}
	}
}

fn provider_capabilities(provider string) Capabilities {
	_ = provider
	return Capabilities{
		events: true
	}
}

pub fn http_match_from_plan(pipeline runtime_plan.PipelinePlan) HttpMatch {
	return HttpMatch{
		network: pipeline.match.network
		methods: pipeline.match.methods.clone()
		hosts:   pipeline.match.hosts.clone()
		paths:   pipeline.match.paths.clone()
		query:   pipeline.match.query.clone()
		headers: pipeline.match.headers.clone()
	}
}

pub fn listener_pipeline_descriptors(plan runtime_plan.RuntimePlan, listener_id string) []PipelineDescriptor {
	return plan.listener_pipelines(listener_id).map(pipeline_descriptor_from_plan(it))
}

pub fn listener_pipeline_descriptors_with_adapters(plan runtime_plan.RuntimePlan, listener_id string, adapters map[string]AdapterDescriptor) []PipelineDescriptor {
	return plan.listener_pipelines(listener_id).map(pipeline_descriptor_from_plan_with_adapters(it,
		adapters))
}

pub fn match_basic_http_pipeline(plan runtime_plan.RuntimePlan, listener_id string, exchange Exchange) ?PipelineDescriptor {
	pipeline := select_http_pipeline(plan, listener_id, exchange) or { return none }
	return pipeline_descriptor_from_plan(pipeline)
}

pub fn match_basic_http_pipeline_with_adapters(plan runtime_plan.RuntimePlan, listener_id string, exchange Exchange, adapters map[string]AdapterDescriptor) ?PipelineDescriptor {
	pipeline := select_http_pipeline(plan, listener_id, exchange) or { return none }
	return pipeline_descriptor_from_plan_with_adapters(pipeline, adapters)
}

// Keep the legacy basic selector's regex exclusion for existing listeners.
// With network rules, a skipped regex could incorrectly select a later default.
// The data plane uses precompiled regexes in RuntimeRouteRule.
fn select_http_pipeline(plan runtime_plan.RuntimePlan, listener_id string, exchange Exchange) ?runtime_plan.PipelinePlan {
	listener := plan.listeners[listener_id]
	pipelines := plan.listener_pipelines(listener_id)
	enhanced := listener.source_enabled || pipelines.any(!isnil(it.match.network))
	mut facts := netmatch.Facts{}
	if enhanced { facts = exchange_facts(exchange, listener.trust) }
	for pipeline in pipelines {
		mut matcher := http_match_from_plan(pipeline)
		if pipeline.match.path_regexp.trim_space() != '' || pipeline.match.path_regexps.len > 0 {
			if !enhanced { continue }
			req := request_payload(exchange) or { return none }
			mut found := false
			for pattern in pipeline.match.path_regexps {
				mut re := regex.regex_opt(pattern) or { return none }
				start, _ := re.find(req.path)
				if start >= 0 {
					found = true
					break
				}
			}
			if !found && (matcher.paths.len == 0 || !match_path_list(matcher.paths, req.path)) {
				continue
			}
			matcher = HttpMatch{ ...matcher, paths: [] }
		}
		if match_facts(exchange, matcher, mut facts) == .matched { return pipeline }
	}
	return none
}
