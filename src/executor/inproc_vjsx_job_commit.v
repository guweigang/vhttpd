module executor

import vjsx

// The background job can yield to waiting foreground requests before a
// short transaction. No mutex is held across JS, DB or network operations.
fn (mut s VjsxExecutorState) job_commit_transition(idx int, action string) !bool {
	s.mu.@lock()
	defer { s.mu.unlock() }
	if !s.job_active || idx < 0 || idx >= s.lanes.len || s.job_lane_id == ''
		|| s.lanes[idx].id != s.job_lane_id {
		return error('not_isolated_job')
	}
	if action == 'leave' && s.job_commit {
		s.job_commit = false
		return true
	}
	if action != 'try' || s.job_commit { return error('invalid_job_commit') }
	if s.stopping || s.hosts[idx].source_signature != s.cached_source_signature {
		return error('stale_job')
	}
	if s.http_waiting > 0 { return false }
	for i, lane in s.lanes {
		if i != idx && lane.inflight > 0 { return false }
	}
	s.job_commit = true
	return true
}

fn InProcVjsxHostApi.job_commit_builder(mut state VjsxExecutorState, idx int) vjsx.HostValueBuilder {
	return fn [mut state, idx] (ctx &vjsx.Context) vjsx.Value {
		return ctx.js_function(fn [ctx, mut state, idx] (args []vjsx.Value) vjsx.Value {
			action := if args.len == 1 { args[0].to_string() } else { '' }
			ok := state.job_commit_transition(idx, action) or {
				return ctx.js_throw(ctx.js_error(message: err.msg()))
			}
			if action == 'leave' {
				state.signal_lane_available()
			}
			return ctx.js_bool(ok)
		})
	}
}
