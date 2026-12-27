module executor

import time
import vjsx

const default_vjsx_timeout_ms = 5000

struct VjsxTurn {
	session &vjsx.RuntimeSession
	expires u64
	phase   string
}

fn begin_vjsx_turn(session &vjsx.RuntimeSession, timeout_ms int, phase string) VjsxTurn {
	ms := if timeout_ms > 0 { timeout_ms } else { default_vjsx_timeout_ms }
	expires := time.sys_mono_now() + u64(ms) * 1000000
	session.set_deadline(time.now().add(time.millisecond * ms))
	// The turn borrows the heap session only while its caller owns the lane.
	return VjsxTurn{unsafe { session }, expires, phase}
}

fn begin_vjsx_execution(session &vjsx.RuntimeSession) VjsxTurn {
	return begin_vjsx_turn(session, int(session.engine_limits().default_turn_timeout_ms), 'execution')
}

fn (turn VjsxTurn) check() ! {
	reason := turn.session.interrupt_reason()
	if reason == .cancelled {
		return error('inproc_vjsx_executor_cancelled')
	}
	if reason == .deadline || time.sys_mono_now() >= turn.expires {
		if reason == .none { turn.session.cancel() }
		return error('inproc_vjsx_executor_${turn.phase}_timeout')
	}
}

fn (turn VjsxTurn) failure(err IError) IError {
	turn.check() or { return err }
	if err.msg().to_lower().contains('out of memory') {
		turn.session.cancel()
		return error('inproc_vjsx_executor_memory_limit:${err.msg()}')
	}
	return err
}

fn (turn VjsxTurn) checked(value vjsx.Value) !vjsx.Value {
	turn.check() or {
		value.free()
		return err
	}
	return value
}

// Never enter js_std_await with a pending Promise. With no runnable jobs
// QuickJS cannot observe its interrupt hook. Stay on the owning lane and
// check the monotonic budget between jobs and nonblocking event polls.
fn (host VjsxLaneHost) resolve_value(val vjsx.Value) !vjsx.Value {
	if !val.is_promise() { return val.dup_value() }
	session := host.session_handle() or { return error('inproc_vjsx_executor_session_missing') }
	if owner := host.wakeup_owner { owner.begin_poll() }
	defer {
		if owner := host.wakeup_owner { owner.end_poll() }
	}
	turn := begin_vjsx_turn(session, host.promise_timeout_ms, 'promise')
	defer { session.clear_deadline() }
	ctx := session.context()
	for C.JS_PromiseState(ctx.ref, val.ref) == .pending {
		turn.check()!
		ran := session.pump_once() or { return turn.failure(err) }
		if ran { continue }
		host.poll_ready_events() or { return turn.failure(err) }
		if C.JS_PromiseState(ctx.ref, val.ref) == .pending && !ctx.has_ready_task() {
			if owner := host.wakeup_owner {
				select {
					_ := <-owner.poll_signal {}
					time.millisecond {}
				}
			} else {
				time.sleep(time.millisecond)
			}
		}
	}
	turn.check()!
	resolved := ctx.js_await(val) or { return turn.failure(err) }
	return turn.checked(resolved)
}

fn (host VjsxLaneHost) reusable() bool {
	if !host.initialized || host.dirty { return false }
	session := host.session_handle() or { return false }
	return !session.is_interrupted()
}

// The SDK's module eval awaits internally, before the caller can enforce a
// Promise deadline. Use its ABI wrapper to retain the evaluation Promise.
fn (host VjsxLaneHost) eval_module_bounded(source string, filename string, main bool) ! {
	session := host.session_handle() or { return error('inproc_vjsx_executor_session_missing') }
	ctx := session.context()
	turn := begin_vjsx_execution(session)
	defer { session.clear_deadline() }
	mut ref := ctx.js_undefined().ref
	C.vjsx_js_eval_out(ctx.ref, source.str, uint(source.len), filename.str, vjsx.type_module | vjsx.type_compile_only, &ref)
	if C.JS_IsException(ref) != 0 { return turn.failure(ctx.js_exception()) }
	if main { C.js_module_set_import_meta(ctx.ref, ref, true, true) }
	C.vjsx_js_eval_function_out(ctx.ref, ref, &ref)
	evaluated := vjsx.Value{ ref: ref, ctx: *ctx }
	defer { evaluated.free() }
	if evaluated.is_exception() { return turn.failure(ctx.js_exception()) }
	turn.check()!
	resolved := host.resolve_value(evaluated)!
	resolved.free()
}

// JSON conversion can call application-defined getters and toJSON methods.
fn (host VjsxLaneHost) stringify_result(value vjsx.Value) !string {
	session := host.session_handle() or { return error('inproc_vjsx_executor_session_missing') }
	turn := begin_vjsx_execution(session)
	defer { session.clear_deadline() }
	raw := value.json_stringify()
	turn.check()!
	return raw
}
