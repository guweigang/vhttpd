module executor

import json2 as json
import vjsx

fn (e InProcVjsxExecutor) call_plugin_stream_once(mut app EmbeddedHost, req PluginCallRequest, on_frame PluginStreamFrameFn) !PluginStreamCallResponse {
	e.bootstrap_placeholder()!
	lane := e.acquire_next_lane(inproc_vjsx_lane_wait_timeout_ms)!
	defer {
		e.release_lane(lane.id)
	}
	idx := e.lane_index_by_id(lane.id)
	if idx < 0 {
		e.record_lane_error(lane.id, 'inproc_vjsx_executor_lane_not_found')
		return error('inproc_vjsx_executor_lane_not_found')
	}
	e.ensure_lane_host(idx) or {
		e.record_lane_error(lane.id, err.msg())
		return error(err.msg())
	}
	e.run_startup_hooks(mut app, idx, lane) or {
		e.record_lane_error(lane.id, err.msg())
		return error(err.msg())
	}
	e.activate_lane_request_context(idx, mut app, lane.id, HttpLogicDispatchRequest{
		method:     req.op
		path:       '/_plugin/${req.capability}'
		trace_id:   req.trace_id
		request_id: req.request_id
	})
	defer {
		e.clear_lane_request_context(idx)
	}
	mut state := e.state
	state.mu.@lock()
	mut host := state.hosts[idx]
	state.mu.unlock()
	ctx := host.context()
	req_obj := ctx.json_parse(json.encode(req, escape_unicode: true, time_as_unix: true))
	defer {
		req_obj.free()
	}
	entry_kind := if req.capability.trim_space() == '' {
		'plugin'
	} else {
		req.capability.trim_space()
	}
	mut result := host.call_entry(entry_kind, req_obj) or {
		if err.msg() == 'inproc_vjsx_executor_missing_${entry_kind}_handler' {
			host.call_entry('plugin', req_obj) or {
				e.record_lane_error(lane.id, err.msg())
				return error('inproc_vjsx_executor_plugin_handler_failed:${err.msg()}')
			}
		} else {
			e.record_lane_error(lane.id, err.msg())
			return error('inproc_vjsx_executor_plugin_handler_failed:${err.msg()}')
		}
	}
	defer {
		result.free()
	}
	stream := host.open_plugin_stream(result) or {
		e.record_lane_error(lane.id, err.msg())
		return err
	}
	defer { stream.free() }
	if stream.is_function() {
		completed := host.consume_plugin_stream(stream, on_frame) or {
			e.record_lane_error(lane.id, err.msg())
			return error('inproc_vjsx_executor_plugin_stream_failed:${err.msg()}')
		}
		e.record_lane_success(lane.id)
		return PluginStreamCallResponse{
			streamed: true
			response: PluginCallResponse{
				ok:     true
				result: '{"streamed":true,"completed":${completed}}'
			}
		}
	}
	resolved := host.resolve_value(result) or {
		e.record_lane_error(lane.id, err.msg())
		return error('inproc_vjsx_executor_plugin_handler_failed:${err.msg()}')
	}
	defer {
		resolved.free()
	}
	raw := host.stringify_result(resolved) or {
		e.record_lane_error(lane.id, err.msg())
		return err
	}
	e.record_lane_success(lane.id)
	return PluginStreamCallResponse{
		streamed: false
		response: PluginCallResponse{
			ok:     true
			result: raw
		}
	}
}

pub fn (e InProcVjsxExecutor) call_plugin_stream(mut app EmbeddedHost, req PluginCallRequest, on_frame PluginStreamFrameFn) !PluginStreamCallResponse {
	e.remember_app(mut app)
	return e.call_plugin_stream_once(mut app, req, on_frame)
}

// SDK stream_value awaits next() and return() internally. Keep both calls
// visible to the lane so each frame gets its own execution and Promise limits.
// No deadline runs while the downstream consumer applies backpressure.
fn (host VjsxLaneHost) open_plugin_stream(result vjsx.Value) !vjsx.Value {
	open := host.context().eval('value => {
		if (value == null || typeof value[Symbol.asyncIterator] !== "function") return null;
		const iterator = value[Symbol.asyncIterator]();
		return async (cancel, reason) => {
			if (cancel) {
				if (iterator.return !== undefined) await iterator.return(reason);
				return null;
			}
			const frame = await iterator.next();
			return frame.done ? null : String(JSON.stringify(frame.value));
		};
	}')!
	defer { open.free() }
	return host.call_handler(open, result)
}

fn (host VjsxLaneHost) consume_plugin_stream(stream vjsx.Value, on_frame PluginStreamFrameFn) !bool {
	for {
		frame := host.call_handler_resolved(stream, false, '')!
		if frame.is_null() {
			frame.free()
			return true
		}
		raw := frame.to_string()
		frame.free()
		more := on_frame(raw) or {
			if cancelled := host.call_handler_resolved(stream, true, err.msg()) {
				cancelled.free()
			}
			return err
		}
		if !more {
			cancelled := host.call_handler_resolved(stream, true, 'stream cancelled')!
			cancelled.free()
			return false
		}
	}
	return true
}
