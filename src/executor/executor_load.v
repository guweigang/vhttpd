module executor

import time

pub struct ExecutorLoad {
pub:
	vjsx_lanes              []VjsxLaneMetrics
	available               bool
	embedded                bool
	concurrency_observed    bool
	capacity                int
	occupied                int
	inflight                int
	waiting                 int
	usable                  int
	stopping                bool
	queue_waits_total       i64
	queue_timeouts_total    i64
	last_queue_timeout_unix i64
	queue_timeout_ms        int
	queue_capacity          int = -1
	execution_timeout_ms    int
}

pub fn (e InProcVjsxExecutor) http_load_snapshot() ExecutorLoad {
	mut state := e.state
	state.mu.@lock()
	defer { state.mu.unlock() }
	configured := state.facade.config.execution_timeout_ms
	timeout_ms := if configured > 0 { configured } else { default_vjsx_timeout_ms }
	mut occupied := 0
	mut inflight := 0
	mut usable := 0
	now := time.sys_mono_now()
	mut metrics := []VjsxLaneMetrics{cap: state.lanes.len}
	for idx, lane in state.lanes {
		h := state.lane_health[idx] or { VjsxLaneHealth{} }
		metrics << VjsxLaneMetrics{
			...h.stats
			id:                   lane.id
			inflight:             lane.inflight
			served_requests:      lane.served_requests
			backoff_remaining_ms: if h.cooling(now) {
				i64((h.retry_ns - now + 999999) / 1000000)
			} else {
				i64(0)
			}
		}
		// Keep per-lane diagnostics, but the reserved worker cannot serve HTTP.
		if state.job_lane_id != '' && lane.id == state.job_lane_id { continue }
		if lane.inflight > 0 { occupied++ }
		inflight += lane.inflight
		if !h.cooling(now) && (lane.healthy || lane.dirty) { usable++ }
	}
	return ExecutorLoad{ vjsx_lanes: metrics, available: true, embedded: true, concurrency_observed: true, capacity: state.lanes.len - int(state.job_lane_id != ''), occupied: occupied, inflight: inflight, usable: usable, waiting: state.http_waiting, stopping: state.stopping, queue_waits_total: state.http_queue_waits, queue_timeouts_total: state.http_queue_timeouts, last_queue_timeout_unix: state.http_last_queue_timeout, queue_timeout_ms: state.facade.config.lane_queue_timeout(), execution_timeout_ms: timeout_ms }
}

// Scheduled IMAP and other asynchronous host operations can occupy a single
// lane across several network round trips. Keep queue time bounded separately
// from execution time and report the same limit in runtime metrics.
fn (cfg VjsxRuntimeFacadeConfig) lane_queue_timeout() int {
	ms := cfg.variables.policy('vjsx_queue_timeout_ms').int()
	return if ms > 0 && ms <= 60000 {ms} else {inproc_vjsx_lane_wait_timeout_ms}
}
