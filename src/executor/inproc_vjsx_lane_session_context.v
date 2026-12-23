module executor

import memidle
import upstream.transport

struct InProcVjsxRequestContext {
mut:
	active     bool
	app        ?EmbeddedHost
	lane_id    string
	request_id string
	trace_id   string
	method     string
	path       string
}

fn (e InProcVjsxExecutor) activate_lane_request_context(idx int, mut app EmbeddedHost, lane_id string, req HttpLogicDispatchRequest) {
	if idx < 0 {
		return
	}
	mut state := e.state
	state.mu.@lock()
	defer {
		state.mu.unlock()
	}
	if idx >= state.hosts.len {
		return
	}
	normalized_path, _ := transport.WorkerHttpRequestCodec.normalize_request_target(req.path)
	state.hosts[idx].request_ctx = InProcVjsxRequestContext{
		active:     true
		app:        EmbeddedHost(app)
		lane_id:    lane_id
		request_id: req.request_id
		trace_id:   req.trace_id
		method:     req.method.to_upper()
		path:       normalized_path
	}
	state.hosts[idx].app_ref = app
}

fn (e InProcVjsxExecutor) clear_lane_request_context(idx int) {
	if idx < 0 {
		return
	}
	mut state := e.state
	state.mu.@lock()
	defer {
		state.mu.unlock()
	}
	if idx >= state.hosts.len {
		return
	}
	state.hosts[idx].request_ctx = InProcVjsxRequestContext{}
}

pub fn (e InProcVjsxExecutor) pump_all_lane_sessions() ! {
	mut state := e.state
	state.mu.@lock()
	lanes := state.lanes.clone()
	state.mu.unlock()
	// WebSocket timers still live inside each lane-owned QuickJS session. Hosts
	// must explicitly pump them from the lane worker thread instead of touching
	// RuntimeSession from the caller thread.
	for lane in lanes {
		e.request_lane_pump(lane)!
	}
}

fn (e InProcVjsxExecutor) enter_lane_http_request(idx int, mut app EmbeddedHost, lane_id string, req HttpLogicDispatchRequest) VjsxLaneHost {
	mut state := e.state
	normalized_path, _ := transport.WorkerHttpRequestCodec.normalize_request_target(req.path)
	upper_method := req.method.to_upper()
	state.mu.@lock()
	defer { state.mu.unlock() }
	state.hosts[idx].request_ctx = InProcVjsxRequestContext{
		active:     true
		app:        EmbeddedHost(app)
		lane_id:    lane_id
		request_id: req.request_id
		trace_id:   req.trace_id
		method:     upper_method
		path:       normalized_path
	}
	state.hosts[idx].app_ref = app
	return state.hosts[idx]
}

fn (e InProcVjsxExecutor) leave_lane_http_request(idx int, lane_id string, success bool) {
	mut state := e.state
	state.mu.@lock()
	defer { state.mu.unlock() }
	if idx >= 0 && idx < state.hosts.len {
		state.hosts[idx].request_ctx = InProcVjsxRequestContext{}
	}
	if success {
		for i, lane in state.lanes {
			if lane.id == lane_id {
				state.note_lane_success(i)
				state.lanes[i].healthy = true
				state.lanes[i].dirty = false
				state.lanes[i].last_error = ''
				break
			}
		}
	}
}

fn (e InProcVjsxExecutor) prepare_lane_http_dispatch(idx int, mut app EmbeddedHost, lane_id string, req HttpLogicDispatchRequest) (VjsxLaneHost, bool) {
	mut state := e.state
	normalized_path, _ := transport.WorkerHttpRequestCodec.normalize_request_target(req.path)
	upper_method := req.method.to_upper()
	state.mu.@lock()
	if idx >= 0 && idx < state.hosts.len {
		host := state.hosts[idx]
		if host.reusable()
			&& state.cached_source_signature != ''
			&& host.source_signature == state.cached_source_signature
			&& host.startup_completed && state.app_startup_completed
			&& state.app_startup_source_signature == host.source_signature {
			state.hosts[idx].request_ctx = InProcVjsxRequestContext{
				active:     true
				app:        EmbeddedHost(app)
				lane_id:    lane_id
				request_id: req.request_id
				trace_id:   req.trace_id
				method:     upper_method
				path:       normalized_path
			}
			state.hosts[idx].app_ref = app
			prepared := state.hosts[idx]
			state.mu.unlock()
			return prepared, true
		}
	}
	state.mu.unlock()
	return VjsxLaneHost{}, false
}

fn (e InProcVjsxExecutor) finish_lane_http_dispatch(idx int, lane_id string, success bool, execution_ns i64) i64 {
	mut gc_ns := i64(0)
	mut state := e.state
	state.mu.@lock()
	if idx >= 0 && idx < state.hosts.len {
		state.hosts[idx].request_ctx = InProcVjsxRequestContext{}
	}
	for i, lane in state.lanes {
		if lane.id == lane_id {
			if success {
				state.note_lane_success(i)
				state.lanes[i].healthy = true
				state.lanes[i].dirty = false
				state.lanes[i].last_error = ''
			}
			if i < state.lane_health.len { state.lane_health[i].observe_http(execution_ns) }
			state.finish_lane_timer(i)
			gc_ns = e.finish_lane_runtime_locked(mut state, i)
			if state.lanes[i].inflight > 0 {
				state.lanes[i].inflight--
				memidle.end()
			}
			break
		}
	}
	state.mu.unlock()
	ch := state.lane_avail_ch
	if ch.cap > 0 {
		select {
			ch <- true {}
			else {}
		}
	}
	e.try_schedule_websocket_mailboxes()
	return gc_ns
}
