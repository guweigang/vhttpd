module main

import executor
import json2 as json
import log
import time
import application_logs

// Bounded per-listener state; owned by ControlPlaneRuntime.mu. Keys are pipeline
// IDs, never request URLs. Empty ID covers requests without a compiled route.
struct HttpObservations {
mut:
	total HttpObservedMetrics
	routes map[string]HttpObservedMetrics
	errors HttpObservationRing
	requests map[string]HttpObservationRing
	buckets map[i64]HttpObservationBucket
	last_bucket_unix i64
	window_reset_unix i64
}

fn http_metrics_record(previous HttpObservedMetrics, status int, duration_ms i64, at_unix i64) HttpObservedMetrics {
	duration := if duration_ms > 0 { duration_ms } else { i64(0) }
	mut buckets := previous.duration_buckets
	for i, upper in [i64(1), 5, 10, 50, 100, 500, 1000, 5000]! {
		if duration <= upper { buckets[i]++ }
	}
	buckets[8]++ // +Inf; buckets are cumulative.
	return HttpObservedMetrics{
		requests_total: previous.requests_total + 1
		errors_total: previous.errors_total + if status >= 400 { i64(1) } else { i64(0) }
		client_errors_total: previous.client_errors_total + if status >= 400 && status < 500 { i64(1) } else { i64(0) }
		server_errors_total: previous.server_errors_total + if status >= 500 { i64(1) } else { i64(0) }
		timeouts_total: previous.timeouts_total + if status in [408, 504] { i64(1) } else { i64(0) }
		duration_sum_ms: previous.duration_sum_ms + duration
		duration_count: previous.duration_count + 1
		duration_max_ms: if duration > previous.duration_max_ms { duration } else { previous.duration_max_ms }
		duration_buckets: buckets
		last_status: status
		last_completed_unix: at_unix
	}
}

fn (mut observations HttpObservations) record(pipeline string, method string, status int, duration_ms i64, observation_id string, at_unix i64) {
	observations.record_staged(pipeline,method,status,duration_ms,observation_id,at_unix,executor.AdminHttpStages{}, [], '', duration_ms * 1000)
}

fn (mut observations HttpObservations) record_staged(pipeline string, method string, status int, duration_ms i64, observation_id string, at_unix i64, stages executor.AdminHttpStages, hops []executor.AdminHttpRouteHop, rejection string, duration_us i64) {
	observations.total = http_metrics_record(observations.total, status, duration_ms, at_unix)
	key := if pipeline in observations.routes || observations.routes.len < 512 { pipeline } else { '@overflow' }
	previous := observations.routes[key] or { HttpObservedMetrics{} }
	observations.routes[key] = http_metrics_record(previous, status, duration_ms, at_unix)
	observations.record_window(key, status, duration_ms, at_unix)
	if duration_ms < 1 && status < 400 { return }
	mut path := hops.clone()
	if path.len > 0 {
		path[0] = executor.AdminHttpRouteHop{ ...path[0], duration_us: duration_us }
	}
	entry := executor.AdminHttpObservationError{
		duration_us: duration_us
		hops: path
		rejection: rejection
		stages: stages
		pipeline_id: key
		method: method
		status: status
		duration_ms: duration_ms
		observation_id: observation_id
		at_unix: at_unix
	}
	if duration_ms >= 1 {
		mut samples := observations.requests[key] or { HttpObservationRing{} }
		samples.append(entry, 50)
		observations.requests[key] = samples
	}
	if status >= 400 {
		observations.errors.append(entry, 20)
	}
}

// Read synchronously while the request context is alive. Borrowing avoids an
// otherwise boxed copy of the large context on every completed request.
fn (mut app App) complete_http_observation(ctx &Context, started i64, observation_id string) {
	status := if ctx.res.status_code > 0 { ctx.res.status_code } else { 200 }
	total_ns := time.sys_mono_now() - started
	duration_ms := total_ns / 1000000
	stages := ctx.observed_stages(total_ns)
	at_unix := time.now().unix()
	// One completion belongs to the entry listener. Application logs still
	// identify the last pipeline that handled the request.
	entry_pipeline := if ctx.observed_hops.len > 0 { ctx.observed_hops[0].pipeline } else { ctx.observed_pipeline }
	app.control_plane.mu.@lock()
	pipeline := if entry_pipeline in app.control_plane.http_observations.routes || app.control_plane.http_observations.routes.len < 512 { entry_pipeline } else { '@overflow' }
	app.control_plane.http_observations.record_staged(entry_pipeline, ctx.req.method.str(), status, duration_ms, observation_id, at_unix, stages, ctx.observed_hops, ctx.observed_rejection, total_ns / 1000)
	app.control_plane.mu.unlock()
	scope := app.control_plane.application_log_scope(ctx.observed_pipeline, app.app_build_cfg.plan_listener_id)
	mut application_log := application_logs.shared()
	application_log.append(scope, application_logs.Record{
		observation_id: observation_id
		pipeline_id:ctx.observed_pipeline
		request_id:if ctx.observed_request_id != '' { ctx.observed_request_id } else { observation_id }
		trace_id:ctx.observed_trace_id
		level:if status >= 500 { 'error' } else if status >= 400 { 'warn' } else { 'info' }
		source:'request'
		message:'${ctx.req.method} ${status} ${duration_ms} ms'
	})
	if timing := ctx.observed_timing {
		if timing.profile != none {
			eprintln(http_profile_line(timing, observation_id, app.app_build_cfg.plan_listener_id,
				pipeline, status, total_ns))
		}
	}
	if http_observation_should_log(status, duration_ms, log.get_level()) {
		entry := executor.AdminHttpObservationError{stages:stages,pipeline_id: pipeline, method: ctx.req.method.str(), status: status, duration_ms: duration_ms, observation_id: observation_id, at_unix: at_unix}
		line := http_observation_log(app.app_build_cfg.plan_listener_id, entry)
		if status >= 400 { log.warn(line) } else { log.info(line) }
	}
}

fn http_observation_should_log(status int, duration_ms i64, level log.Level) bool {
	return if status >= 400 {
		int(level) >= int(log.Level.warn)
	} else {
		duration_ms >= 1 && int(level) >= int(log.Level.info)
	}
}

// Allowlisted structured completion log: never include URL, headers, body or errors.
fn http_observation_log(listener string, entry executor.AdminHttpObservationError) string {
	return '[http.observation] ' + json.encode({'observation_id': entry.observation_id, 'listener': listener, 'pipeline': entry.pipeline_id, 'method': entry.method, 'status': '${entry.status}', 'duration_ms': '${entry.duration_ms}', 'at_unix': '${entry.at_unix}', 'queue_ms':'${entry.stages.queue_ms:.3f}', 'vjsx_ms':'${entry.stages.vjsx_ms:.3f}', 'adapter_ms':'${entry.stages.adapter_ms:.3f}', 'other_ms':'${entry.stages.other_ms:.3f}', 'queue_observed':'${entry.stages.queue_observed}', 'vjsx_observed':'${entry.stages.vjsx_observed}', 'adapter_observed':'${entry.stages.adapter_observed}', 'stages_available':'${entry.stages.available}'}, escape_unicode: true)
}
