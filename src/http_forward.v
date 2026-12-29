module main

import time
import executor
import veb

// Publish the real data-plane owners before startup. Each hop takes a fresh
// dispatch snapshot from that owner, including after a plan replacement.
fn bind_http_forward_targets(mut bindings []MultiServerAppBinding) {
	mut targets := map[string]&App{}
	for binding in bindings {
		cfg := binding.listener.runtime_cfg
		id := cfg.plan_listener_id
		if !cfg.serve_data_plane || cfg.ssl_enabled || cfg.plan.listeners[id].protocol != 'http' {
			continue
		}
		if control := cfg.plan.control.listener {
			if control.id == id { continue }
		}
		targets[id] = binding.app
	}
	for mut binding in bindings {
		binding.app.lifecycle.forward_targets = targets
	}
}

fn replace_forwarded_header(name string) bool {
	key := name.to_lower()
	return key.starts_with('x-forwarded-') || key in ['forwarded', 'x-real-ip']
}

fn forward_http(mut app App, mut ctx Context, listener string, req MatchedHttpPipelineRequest, scheme string) veb.Result {
	// A synthetic /dispatch request must never grant access to another App.
	if req.path != ctx.req.url || req.method != ctx.req.method.str() {
		ctx.res.set_status(.not_found)
		return ctx.text('Not Found')
	}
	mut target := app.lifecycle.forward_targets[listener] or {
		ctx.res.set_status(.service_unavailable)
		return ctx.text('Forward target unavailable')
	}
	if ctx.forward_depth >= 8 || voidptr(target) == voidptr(app) {
		ctx.res.set_status(.bad_gateway)
		return ctx.text('Forward loop')
	}
	if !http_ingress_admitted(mut target.lifecycle.http, mut ctx) { return veb.no_result() }
	if ctx.forward_depth == 0 {
		mut h := ctx.req.header
		host := h.get(.host) or { ctx.req.host }
		for key in h.unique_keys() {
			if replace_forwarded_header(key) {
				h.delete_custom(key)
			}
		}
		h.set(.x_forwarded_host, host)
		if req.remote_addr != '' { h.set(.x_forwarded_for, req.remote_addr) }
		ctx.req.header = h
		apply_data_plane_scheme(mut ctx, scheme)
	}
	// The matched destination appends its own hop. Keep an index, never a
	// pointer into the slice, across nested Forward calls.
	index := ctx.observed_hops.len
	start := if ctx.observed_timing != none { time.sys_mono_now() } else { i64(0) }
	defer {
		if index < ctx.observed_hops.len {
			offset := (start - ctx.observed_start_ns) / 1000
			ctx.observed_hops[index] = executor.AdminHttpRouteHop{
				...ctx.observed_hops[index]
				start_us: offset
				duration_us: (time.sys_mono_now() - ctx.observed_start_ns) / 1000 - offset
			}
		}
	}
	ctx.forward_depth++
	defer { ctx.forward_depth-- }
	view := HttpDispatchView{ ...target.http_dispatch_view(), scheme: scheme }
	view.prepare_source(mut ctx)
	if !is_websocket_upgrade(ctx.req) {
		if result := target.protocols.try_route_http(mut target, mut ctx, req.method, req.path, view) {
			return result
		}
	}
	return HttpIngressRuntime.handle_on_view(mut target, mut ctx, req.method, req.path, req.body_on_head, view)
}
