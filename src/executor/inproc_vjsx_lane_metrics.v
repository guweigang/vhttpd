module executor

import time
import math

// Only plain counters cross the admin boundary. In particular neither JS
// handles nor application error messages are part of the snapshot.
pub struct VjsxLaneMetrics {
pub mut:
	id                       string
	inflight                 int
	served_requests          i64
	runtime_requests         i64
	runtime_starts           i64
	rebuilds                 i64
	last_rebuild_reason      string
	request_limit_recycles   i64
	memory_used_bytes        i64
	memory_peak_sample_bytes i64
	memory_sample_unix       i64
	gc_runs                  i64
	gc_ns                    i64
	http_executions          i64
	http_execution_ns        i64
	max_http_execution_ns    i64
	turns                    i64
	turn_ns                  i64
	max_turn_ns              u64
	failures                 i64
	execution_timeouts       i64
	promise_timeouts         i64
	memory_limit_errors      i64
	last_failure_reason      string
	consecutive_failures     int
	backoff_remaining_ms     i64
	backoff_activations      i64
}

struct VjsxLaneHealth {
mut:
	stats           VjsxLaneMetrics
	started_ns      u64
	retry_ns        u64
	failed          bool
	maintenance_due bool
	reset_reason    string
}

fn (h VjsxLaneHealth) cooling(now u64) bool {
	return h.retry_ns > now
}

fn (mut h VjsxLaneHealth) begin(now u64) {
	h.started_ns = now
	h.failed = false
}

fn (mut h VjsxLaneHealth) fail(message string, now u64) {
	if h.failed || message == 'inproc_vjsx_executor_lane_backoff' { return }
	h.failed = true
	h.stats.failures++
	h.stats.consecutive_failures++
	if message.contains('inproc_vjsx_executor_promise_timeout') {
		h.stats.promise_timeouts++
		h.reset_reason = 'promise_timeout'
	} else if message.contains('inproc_vjsx_executor_execution_timeout') || message.contains('QuickJS execution deadline exceeded') {
		h.stats.execution_timeouts++
		h.reset_reason = 'execution_timeout'
	} else if message.contains('inproc_vjsx_executor_memory_limit') || message.contains('InternalError: out of memory') {
		h.stats.memory_limit_errors++
		h.reset_reason = 'memory_limit'
	} else if message == 'inproc_vjsx_executor_cancelled' {
		h.reset_reason = 'cancelled'
	} else {
		h.reset_reason = 'lane_error'
	}
	h.stats.last_failure_reason = h.reset_reason
	if h.stats.consecutive_failures >= 3 {
		shift := math.min(h.stats.consecutive_failures - 3, 5)
		h.retry_ns = now + u64(math.min(1 << shift, 30)) * 1000000000
		h.stats.backoff_activations++
	}
}

fn (mut h VjsxLaneHealth) observe_http(elapsed i64) {
	if elapsed < 0 { return }
	h.stats.http_executions++
	h.stats.http_execution_ns += elapsed
	if elapsed > h.stats.max_http_execution_ns { h.stats.max_http_execution_ns = elapsed }
}

fn (mut h VjsxLaneHealth) success(limit int) {
	h.stats.consecutive_failures = 0
	h.retry_ns = 0
	h.stats.runtime_requests++
	h.maintenance_due = h.stats.runtime_requests % 256 == 0 || (limit > 0 && h.stats.runtime_requests >= limit)
}

fn (mut h VjsxLaneHealth) sample(bytes i64) {
	h.stats.memory_used_bytes = bytes
	if bytes > h.stats.memory_peak_sample_bytes { h.stats.memory_peak_sample_bytes = bytes }
	h.stats.memory_sample_unix = time.now().unix()
}

fn (mut h VjsxLaneHealth) published(bytes i64) {
	if h.stats.runtime_starts > 0 {
		h.stats.rebuilds++
		h.stats.last_rebuild_reason = if h.reset_reason != '' { h.reset_reason } else { 'reload' }
	}
	h.reset_reason = ''
	h.stats.runtime_starts++
	h.stats.runtime_requests = 0
	h.maintenance_due = false
	h.sample(bytes)
}

fn (mut state VjsxExecutorState) note_lane_failure(idx int, message string) {
	if idx >= 0 && idx < state.lane_health.len {
		state.lane_health[idx].fail(message, time.sys_mono_now())
	}
}

// Background hooks do not all call record_lane_error. Count a fatal
// interruption before destroying its session, without treating missing
// optional hooks as application failures.
fn (e InProcVjsxExecutor) note_background_failure(idx int, message string) {
	mut state := e.state
	state.mu.@lock()
	defer { state.mu.unlock() }
	if idx < 0 || idx >= state.hosts.len { return }
	if session := state.hosts[idx].session_handle() {
		if !session.is_interrupted() { return }
	}
	state.note_lane_failure(idx, message)
}

fn (mut state VjsxExecutorState) note_lane_success(idx int) {
	state.lanes[idx].served_requests++
	if idx < state.lane_health.len {
		state.lane_health[idx].success(state.facade.config.max_requests)
	}
}

// Called with state.mu held, after borrowed values are freed but before
// relinquishing the exclusive lane. Never traverse a JS heap under state.mu.
fn (e InProcVjsxExecutor) finish_lane_runtime_locked(mut state VjsxExecutorState, idx int) i64 {
	mut gc_ns := i64(0)
	if idx < 0 || idx >= state.hosts.len { return 0 }
	session := state.hosts[idx].session_handle() or { return 0 }
	interrupted := session.is_interrupted()
	mut recycle := false
	if idx < state.lane_health.len {
		if interrupted {
			state.note_lane_failure(idx, if session.interrupt_reason() == .deadline {
				'inproc_vjsx_executor_execution_timeout'
			} else {
				'inproc_vjsx_executor_cancelled'
			})
		} else if state.lane_health[idx].maintenance_due {
			state.lane_health[idx].maintenance_due = false
			limit := state.facade.config.max_requests
			recycle = limit > 0 && state.lane_health[idx].stats.runtime_requests >= limit
			if recycle {
				state.lane_health[idx].stats.request_limit_recycles++
				state.lane_health[idx].reset_reason = 'max_requests'
			} else {
				state.mu.unlock()
				start := time.sys_mono_now()
				session.runtime().update_stack_top()
				session.runtime().run_gc()
				elapsed := time.sys_mono_now() - start
				bytes := session.memory_usage().memory_used_size
				state.mu.@lock()
				state.lane_health[idx].stats.gc_runs++
				gc_ns = i64(elapsed)
				state.lane_health[idx].stats.gc_ns += gc_ns
				state.lane_health[idx].sample(bytes)
			}
		}
	}
	if interrupted || recycle {
		state.mu.unlock()
		e.reset_lane_host(idx)
		state.mu.@lock()
	}
	return gc_ns
}

fn (mut state VjsxExecutorState) finish_lane_timer(idx int) {
	if idx >= state.lane_health.len || state.lane_health[idx].started_ns == 0 { return }
	elapsed := time.sys_mono_now() - state.lane_health[idx].started_ns
	state.lane_health[idx].started_ns = 0
	state.lane_health[idx].stats.turns++
	state.lane_health[idx].stats.turn_ns += i64(elapsed)
	if elapsed > state.lane_health[idx].stats.max_turn_ns {
		state.lane_health[idx].stats.max_turn_ns = elapsed
	}
}
