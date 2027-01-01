module executor

import json2 as json
import sync
import time
import vjsx

pub interface DatabaseFacade {
	EmbeddedHost
mut:
	vjsx_database_backend(engine_id string) !DatabaseBackend
}

// A plain-data port avoids executor -> dbx -> provider -> executor cycles.
// Implementations must be thread-safe and must not capture any QuickJS value.
// run_fn borrows its cancellation callback only until it returns.
pub struct DatabaseBackend {
pub:
	run_fn   fn (string, fn () bool) !string @[required]
	close_fn fn () @[required]
}

fn (backend DatabaseBackend) close() { backend.close_fn() }

struct DatabaseWireRequest {
	gateway string
	mode string
	branch string
	database string
	database_oid string
	op         string
	timeout_ms int
	session_id string
}

@[heap]
struct VjsxDatabaseBridge {
mut:
	mu       sync.Mutex
	closed   bool
	workers  int
	started  int
	jobs     chan &VjsxDatabaseWork = chan &VjsxDatabaseWork{cap: 96}
	database ?DatabaseBackend
}

fn (mut bridge VjsxDatabaseBridge) close() {
	bridge.mu.@lock()
	if bridge.closed {
		bridge.mu.unlock()
		return
	}
	bridge.closed = true
	bridge.jobs.close()
	database := bridge.database
	bridge.mu.unlock()
	if service := database { spawn service.close() }
}

fn InProcVjsxHostApi.database_builder(mut state VjsxExecutorState, idx int) vjsx.HostValueBuilder {
	return fn [mut state, idx] (ctx &vjsx.Context) vjsx.Value {
		mut bridge := &VjsxDatabaseBridge{}
		ctx.register_host_cleanup(fn [mut bridge] () { bridge.close() })
		return ctx.js_function(fn [ctx, mut bridge, mut state, idx] (args []vjsx.Value) vjsx.Value {
			state.mu.@lock()
			engine_id := state.application_log_scope.engine_id
			mut session := state.hosts[idx].session_handle() or {
				state.mu.unlock()
				return ctx.js_throw(ctx.js_error(message: 'database_session_unavailable'))
			}
			state.mu.unlock()
			if args.len > 0 && args[0].to_string() == '__drain' {
				session.drain_host_async_events() or {
					return ctx.js_throw(ctx.js_error(
						message: err.msg()
					))
				}
				ctx.drain_ready_tasks() or { return ctx.js_throw(ctx.js_error(message: err.msg())) }
				return ctx.js_undefined()
			}
			if args.len == 0 { return ctx.js_throw(ctx.js_error(message: 'invalid_db_request')) }
			request_json := args[0].to_string()
			req := json.decode[DatabaseWireRequest](request_json) or {
				return ctx.js_throw(ctx.js_error(
					message: 'invalid_db_request'
				))
			}
			if req.timeout_ms <= 0 {
				return ctx.js_throw(ctx.js_error(message: 'invalid_timeout', name: 'TypeError'))
			}
			if bridge.database == none {
				access := state.request_host(idx, .request_only) or {
					return ctx.js_throw(ctx.js_error(
						message: 'database_host_unavailable'
					))
				}
				mut host := access.host
				if mut host is DatabaseFacade {
					backend := host.vjsx_database_backend(engine_id) or {
						return ctx.js_throw(ctx.js_error(
							message: err.msg()
						))
					}
					bridge.database = backend
				} else {
					return ctx.js_throw(ctx.js_error(message: 'database_unavailable'))
				}
			}
			database := bridge.database or {
				return ctx.js_throw(ctx.js_error(
					message: 'database_unavailable'
				))
			}
			bridge.mu.@lock()
			// Reserve bounded cleanup admission so saturated query workers cannot
			// prevent an idle transaction from rolling back on timeout/abort.
			limit := if req.op == 'rollback' { 96 } else { 64 }
			if bridge.closed || bridge.workers >= limit {
				bridge.mu.unlock()
				return ctx.js_throw(ctx.js_error(message: 'database_busy_or_closed'))
			}
			bridge.workers++
			bridge.mu.unlock()
			operation := session.start_host_async_operation(kind: 'dbx', timeout_ms: req.timeout_ms) or {
				bridge.mu.@lock()
				bridge.workers--
				bridge.mu.unlock()
				return ctx.js_throw(ctx.js_error(message: err.msg()))
			}
			if args.len > 1 && !args[1].is_undefined() && !args[1].is_null() {
				operation.bind_abort_signal(args[1]) or {
					operation.completion.cancel('invalid AbortSignal')
					operation.promise.free()
					bridge.mu.@lock()
					bridge.workers--
					bridge.mu.unlock()
					return ctx.js_throw(ctx.js_error(message: err.msg(), name: 'TypeError'))
				}
			}
			bridge.submit(&VjsxDatabaseWork{
				submitted_at: database_queue_clock()
				database: database
				req: req
				request_json: request_json
				port: operation.completion
				token: operation.cancel
			})
			return operation.promise
		})
	}
}

// Admission reserves a slot before constructing the Promise. The channel
// fits every reserved slot, including rollback capacity. No JS values leave
// the lane and each operation still owns a separate callback lifetime.
fn (mut bridge VjsxDatabaseBridge) submit(work &VjsxDatabaseWork) {
	bridge.mu.@lock()
	if bridge.closed {
		bridge.workers--
		bridge.mu.unlock()
		work.port.reject('database_busy_or_closed')
		return
	}
	if bridge.started < bridge.workers {
		bridge.started++
		spawn bridge.serve_database()
	}
	bridge.jobs <- work
	bridge.mu.unlock()
}

@[inline]
fn database_queue_clock() i64 {
	$if pg_profile ? { return time.sys_mono_now() }
	return 0
}

fn (mut bridge VjsxDatabaseBridge) serve_database() {
	for {
		work := <-bridge.jobs or { return }
		$if pg_profile ? {
			if work.req.op == 'query' && work.request_json.contains(' AS OF COMMIT ') {
				eprintln('pg_queue wait_us=${(database_queue_clock()-work.submitted_at)/1000}')
			}
		}
		run_scoped_database_work(work) or { work.port.reject('database_callback_scope_failed:${err}') }
		bridge.mu.@lock()
		bridge.workers--
		bridge.mu.unlock()
	}
}

// Cancellation callbacks are borrowed by the synchronous native backend. The
// worker scope releases their trampolines only after all backend work returns.
fn vjsx_database_worker_run(database DatabaseBackend, req DatabaseWireRequest, request_json string, port vjsx.RuntimeHostAsyncCompletionPort, token vjsx.RuntimeHostAsyncCancelToken) {
	clock := time.new_stopwatch()
	stop := fn [clock, token, req] () bool {
		return token.is_cancelled() || clock.elapsed().milliseconds() >= req.timeout_ms
	}
	response := database.run_fn(request_json, stop) or {
		if clock.elapsed().milliseconds() >= req.timeout_ms {
			port.timeout()
		} else if !token.is_cancelled() {
			port.reject(err.msg())
		}
		if req.session_id != '' && stop() {
			database.run_fn(json.encode(DatabaseWireRequest{ ...req, op: 'rollback', session_id: req.session_id }), fn () bool {
				return false
			}) or {}
		}
		return
	}
	if clock.elapsed().milliseconds() >= req.timeout_ms { port.timeout() }
	delivered := port.resolve_text(response)
	// BEGIN may finish after an abort/close has won. Never orphan its lease.
	if !delivered && req.op == 'begin' {
		begin := json.decode[DatabaseWireRequest](response) or { return }
		database.run_fn(json.encode(DatabaseWireRequest{ ...req, op: 'rollback', session_id: begin.session_id }), fn () bool {
			return false
		}) or {}
	}
}
