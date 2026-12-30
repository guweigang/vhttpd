module executor

import time
import memidle

pub fn (e InProcVjsxExecutor) select_next_lane() !VjsxExecutionLane {
	mut state := e.state
	state.mu.@lock()
	defer {
		state.mu.unlock()
	}
	if state.stopping { return error('inproc_vjsx_executor_closed') }
	if state.lanes.len == 0 {
		return error('inproc_vjsx_executor_no_lanes')
	}
	now := time.sys_mono_now()
	if state.job_commit { return error('inproc_vjsx_executor_no_available_lane') }
	mut cooling := 0
	foreground := state.lanes.len - int(state.job_lane_id != '')
	for offset in 0 .. foreground {
		idx := (state.rr_index + offset) % foreground
		if idx < state.lane_health.len && state.lane_health[idx].cooling(now) {
			cooling++
			continue
		}
		if state.lanes[idx].inflight > 0 {
			continue
		}
		if !state.lanes[idx].healthy && !state.lanes[idx].dirty {
			continue
		}
		if idx < state.lane_health.len { state.lane_health[idx].begin(now) }
		state.lanes[idx].inflight++
		memidle.begin()
		state.rr_index = (idx + 1) % state.lanes.len
		return state.lanes[idx]
	}
	if cooling == foreground { return error('inproc_vjsx_executor_lane_backoff') }
	return error('inproc_vjsx_executor_no_available_lane')
}

fn (e InProcVjsxExecutor) force_select_lane_by_id(lane_id string) !VjsxExecutionLane {
	if lane_id.trim_space() == '' {
		return error('inproc_vjsx_executor_lane_id_missing')
	}
	mut state := e.state
	state.mu.@lock()
	defer {
		state.mu.unlock()
	}
	if state.stopping { return error('inproc_vjsx_executor_closed') }
	for idx, lane in state.lanes {
		if lane.id != lane_id {
			continue
		}
		state.lanes[idx].inflight++
		memidle.begin()
		return state.lanes[idx]
	}
	return error('inproc_vjsx_executor_lane_not_found')
}

fn (e InProcVjsxExecutor) select_lane_by_id(lane_id string) !VjsxExecutionLane {
	if lane_id.trim_space() == '' {
		return error('inproc_vjsx_executor_lane_id_missing')
	}
	mut state := e.state
	state.mu.@lock()
	defer {
		state.mu.unlock()
	}
	if state.stopping { return error('inproc_vjsx_executor_closed') }
	if state.job_commit { return error('inproc_vjsx_executor_no_available_lane') }
	for idx, lane in state.lanes {
		if lane.id != lane_id {
			continue
		}
		now := time.sys_mono_now()
		if idx < state.lane_health.len && state.lane_health[idx].cooling(now) {
			return error('inproc_vjsx_executor_lane_backoff')
		}
		if state.lanes[idx].inflight > 0 {
			return error('inproc_vjsx_executor_no_available_lane')
		}
		if !state.lanes[idx].healthy && !state.lanes[idx].dirty {
			return error('inproc_vjsx_executor_no_available_lane')
		}
		if idx < state.lane_health.len { state.lane_health[idx].begin(now) }
		state.lanes[idx].inflight++
		memidle.begin()
		state.rr_index = (idx + 1) % state.lanes.len
		return state.lanes[idx]
	}
	return error('inproc_vjsx_executor_lane_not_found')
}

pub fn (e InProcVjsxExecutor) acquire_next_lane(timeout_ms int) !VjsxExecutionLane {
	return e.acquire_next_lane_tracked(timeout_ms, false)
}

fn (e InProcVjsxExecutor) acquire_next_lane_tracked(timeout_ms int, track_http bool) !VjsxExecutionLane {
	mut waiting := false
	defer {
		if waiting {
			mut state := e.state
			state.mu.@lock()
			state.http_waiting--
			state.mu.unlock()
		}
	}

	mut remaining_ms := if timeout_ms > 0 { timeout_ms } else { 0 }
	deadline := time.sys_mono_now() + i64(remaining_ms) * 1000000
	for {
		lane := e.select_next_lane() or {
			if err.msg() != 'inproc_vjsx_executor_no_available_lane' {
				return error(err.msg())
			}
			if track_http && !waiting {
				mut state := e.state
				state.mu.@lock()
				state.http_waiting++
				state.http_queue_waits++
				state.mu.unlock()
				waiting = true
			}
			if remaining_ms <= 0 || time.sys_mono_now() >= deadline {
				if track_http {
					mut state := e.state
					state.mu.@lock()
					state.http_queue_timeouts++
					state.http_last_queue_timeout = time.now().unix()
					state.mu.unlock()
				}
				return error(err.msg())
			}
			now_ns := time.sys_mono_now()
			if now_ns >= deadline {
				remaining_ms = 0
				continue
			}
			// A cooling lane can become available without a release signal
			// while another lane is busy. Wake at the first such deadline.
			mut wake_ns := u64(deadline)
			mut state := e.state
			state.mu.@lock()
			for i, health in state.lane_health {
				if health.retry_ns > 0 && health.retry_ns < wake_ns && state.lanes[i].inflight == 0 {
					wake_ns = health.retry_ns
				}
			}
			state.mu.unlock()
			if wake_ns <= now_ns { continue }
			wait_ns := wake_ns - now_ns
			ch := e.state.lane_avail_ch
			if ch.cap > 0 {
				select {
					_ := <-ch {}
					wait_ns {}
				}
			} else {
				time.sleep(time.millisecond * inproc_vjsx_lane_wait_poll_ms)
				remaining_ms -= inproc_vjsx_lane_wait_poll_ms
			}
			continue
		}
		return lane
	}
	return error('inproc_vjsx_executor_no_available_lane')
}

fn (e InProcVjsxExecutor) acquire_lane_by_id(lane_id string, timeout_ms int) !VjsxExecutionLane {
	mut remaining_ms := if timeout_ms > 0 { timeout_ms } else { 0 }
	deadline := time.now().add(time.millisecond * remaining_ms)
	for {
		lane := e.select_lane_by_id(lane_id) or {
			if err.msg() == 'inproc_vjsx_executor_lane_not_found' {
				return error(err.msg())
			}
			if err.msg() != 'inproc_vjsx_executor_no_available_lane' {
				return error(err.msg())
			}
			if remaining_ms <= 0 || time.now() >= deadline {
				return error(err.msg())
			}
			time.sleep(time.millisecond * inproc_vjsx_lane_wait_poll_ms)
			remaining_ms -= inproc_vjsx_lane_wait_poll_ms
			continue
		}
		return lane
	}
	return error('inproc_vjsx_executor_no_available_lane')
}

// A task completion channel only wakes the submitter. HTTP and MCP wait
// separately for pool capacity. Publish after dropping state.mu so a waiter
// can immediately retry selection, including a release just before select.
fn (state &VjsxExecutorState) signal_lane_available() {
	ch := state.lane_avail_ch
	if ch.cap > 0 {
		select {
			ch <- true {}
			else {}
		}
	}
}

pub fn (e InProcVjsxExecutor) release_lane(lane_id string) {
	if lane_id == '' {
		return
	}
	mut state := e.state
	state.mu.@lock()
	for i, lane in state.lanes {
		if lane.id != lane_id {
			continue
		}
		if state.lanes[i].inflight > 0 {
			state.finish_lane_timer(i)
			e.finish_lane_runtime_locked(mut state, i)
			state.lanes[i].inflight--
			memidle.end()
		}
		break
	}
	state.mu.unlock()
	state.signal_lane_available()
	e.try_schedule_websocket_mailboxes()
}
