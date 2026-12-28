module executor

import log
import time
import memidle
import os
import vjsx
import vjsx.runtimejs

pub fn (e InProcVjsxExecutor) ensure_lane_host(idx int) ! {
	memidle.begin()
	defer { memidle.end() }
	mut state := e.state
	state.mu.@lock()
	if state.stopping {
		state.mu.unlock()
		return error('inproc_vjsx_executor_closed')
	}
	if idx >= 0 && idx < state.hosts.len && idx < state.lanes.len {
		if idx < state.lane_health.len && state.lane_health[idx].cooling(time.sys_mono_now()) {
			state.mu.unlock()
			return error('inproc_vjsx_executor_lane_backoff')
		}
		host_fast := state.hosts[idx]
		if host_fast.reusable()
			&& state.cached_source_signature != ''
			&& host_fast.source_signature == state.cached_source_signature {
			state.mu.unlock()
			return
		}
	}
	state.host_builders++
	state.mu.unlock()
	defer {
		state.mu.@lock()
		state.host_builders--
		state.mu.unlock()
	}
	config := e.facade_snapshot().config
	source_signature := e.current_source_signature()
	mut needs_reset := false
	lane_id := if idx >= 0 && idx < state.lanes.len { state.lanes[idx].id } else { '' }
	state.mu.@lock()
	if idx < 0 || idx >= state.hosts.len || idx >= state.lanes.len {
		state.mu.unlock()
		return error('inproc_vjsx_executor_invalid_lane')
	}
	host := state.hosts[idx]
	if host.reusable()
		&& host.source_signature == source_signature {
		state.mu.unlock()
		return
	}
	needs_reset = host.initialized
	state.mu.unlock()
	log.debug('[vhttpd] ensure_lane_host start lane=${lane_id} idx=${idx} needs_reset=${needs_reset} app_entry=${config.app_entry}')
	if needs_reset {
		log.debug('[vhttpd] ensure_lane_host resetting lane=${lane_id} idx=${idx}')
		e.reset_lane_host(idx)
	}

	as_module := VjsxHostLoader.entry_runs_as_module(config.app_entry)!
	mut directory := VjsxBuildDirectory.reserve(config.lane_temp_root(idx, source_signature))!
	// Builders may recreate their output directory; retain an untouched parent.
	temp_root := directory.output_path()
	mut owned_by_lane := false
	defer { if !owned_by_lane { directory.release() } }
	mut session := InProcVjsxRuntimeSessionFactory.new_with_routes(config, state.egress_cache)!
	wake_owner := state.new_lane_wakeup_owner(lane_id) or {
		if !session.is_closed() { session.close() }
		return err
	}
	e.attach_task_session(lane_id, session)
	defer {
		if !owned_by_lane {
			wake_owner.retire()
			state.mu.@lock()
			state.detach_task_session_locked(lane_id)
			state.mu.unlock()
			if !session.is_closed() { session.close() }
		}
	}
	session.set_diagnostic_handler(inproc_vjsx_runtime_session_diagnostic_handler)
	session.configure_event_loop(vjsx.RuntimeSessionEventLoopConfig{
		session_id:     lane_id
		wake_fn:        fn [wake_owner] (req vjsx.RuntimeSessionWakeRequest) {
			wake_owner.schedule(req.wake_at_ms, req.generation)
		}
		cancel_wake_fn: fn [wake_owner] (req vjsx.RuntimeSessionWakeCancelRequest) {
			wake_owner.cancel(req.generation)
		}
		async_ready_fn: fn [wake_owner] (_req vjsx.RuntimeHostAsyncReadyRequest) {
			wake_owner.schedule_async()
		}
	})
	log.debug('[vhttpd] ensure_lane_host runtime ready lane=${lane_id} idx=${idx} module=${as_module} temp_root=${temp_root}')
	mut ctx := session.context()
	InProcVjsxHostApi.install_http_facade(mut ctx)!
	static_meta_json := e.build_startup_runtime_payload(VjsxExecutionLane{ id: lane_id }, 'http', '')
	static_meta_eval := ctx.eval('globalThis.__vhttpd_static_runtime_meta = ' + static_meta_json + ';')!
	static_meta_eval.free()
	mut config_cache := InProcVjsxHostApi.install(mut session, mut state, idx)
	defer { if !owned_by_lane { config_cache.close() } }
	InProcVjsxRuntimeProfileLog.write(lane_id, idx, config.runtime_profile, ctx)
	mut module_binding_ptr := ?&vjsx.ScriptModule(none)
	mut has_http_handler := false
	mut has_websocket_handler := false
	mut has_upstream_handler := false
	mut has_plugin_handler := false
	defer { release_inproc_vjsx_compiler_memory() }
	prepared_entry := e.prepare_inproc_vjsx_module(config, temp_root, lane_id, session, as_module) or {
		return error('inproc_vjsx_executor_bootstrap_failed:${err.msg()}')
	}
	loading := VjsxLaneHost{session: session, promise_timeout_ms: config.promise_timeout_ms}
	mut bootstrap_turn := begin_vjsx_execution(session)
	defer { session.clear_deadline() }
	if as_module {
		log.debug('[vhttpd] ensure_lane_host importing module lane=${lane_id} idx=${idx}')
		js_flag_eval :=
			ctx.eval('var __vhttpd_enable_item_render_streams__ = ${config.enable_item_render_streams};')!
		defer {
			js_flag_eval.free()
		}
		module_binding_value := loading.import_prepared_entry(prepared_entry) or {
			return error('inproc_vjsx_executor_module_import_failed:${err.msg()}')
		}
		bootstrap_turn = begin_vjsx_execution(session)
		has_http_handler =
			InProcVjsxEntryResolver.module_has_callable(&module_binding_value, 'http')
				|| InProcVjsxEntryResolver.global_has_callable(ctx, 'http')
		has_websocket_handler =
			InProcVjsxEntryResolver.module_has_callable(&module_binding_value, 'websocket')
				|| InProcVjsxEntryResolver.global_has_callable(ctx, 'websocket')
		has_upstream_handler =
			InProcVjsxEntryResolver.module_has_callable(&module_binding_value, 'websocket_upstream')
				|| InProcVjsxEntryResolver.global_has_callable(ctx, 'websocket_upstream')
		has_plugin_handler =
			InProcVjsxEntryResolver.module_has_callable(&module_binding_value, 'plugin')
				|| InProcVjsxEntryResolver.module_has_callable(&module_binding_value, 'openai')
				|| InProcVjsxEntryResolver.global_has_callable(ctx, 'plugin')
				|| InProcVjsxEntryResolver.global_has_callable(ctx, 'openai')
		bind_handlers := ctx.js_global('__vhttpd_bind_handlers')
		defer {
			bind_handlers.free()
		}
		if !bind_handlers.is_undefined() && bind_handlers.is_function() {
			entry_exports := module_binding_value.namespace() or {
				mut cleanup_binding := module_binding_value
				cleanup_binding.close()
				return error('inproc_vjsx_executor_module_namespace_failed:${err.msg()}')
			}
			defer {
				entry_exports.free()
			}
			mut bound := session.call(bind_handlers, entry_exports) or {
				mut cleanup_binding := module_binding_value
				cleanup_binding.close()
				return error('inproc_vjsx_executor_export_bind_failed:${err.msg()}')
			}
			defer {
				bound.free()
			}
		}
		// The lane outlives this function; allocate its module binding on the heap.
		module_binding_ptr = &vjsx.ScriptModule{
			...module_binding_value
		}
	} else {
		log.debug('[vhttpd] ensure_lane_host loading script entry lane=${lane_id} idx=${idx}')
		mut entry_exports := loading.load_prepared_script(config, prepared_entry) or {
			return error('inproc_vjsx_executor_bootstrap_failed:${bootstrap_turn.failure(err).msg()}')
		}
		defer {
			entry_exports.free()
		}
		bootstrap_turn = begin_vjsx_execution(session)
		bind_handler := ctx.js_global('__vhttpd_bind_handler')
		defer {
			bind_handler.free()
		}
		bind_handlers := ctx.js_global('__vhttpd_bind_handlers')
		defer {
			bind_handlers.free()
		}
		if !bind_handlers.is_undefined() && bind_handlers.is_function() {
			mut bound := session.call(bind_handlers, entry_exports) or {
				return error('inproc_vjsx_executor_export_bind_failed:${err.msg()}')
			}
			defer {
				bound.free()
			}
		}
		http_handler := ctx.js_global('__vhttpd_handle')
		websocket_handler := ctx.js_global('__vhttpd_websocket_handle')
		upstream_handler := ctx.js_global('__vhttpd_websocket_upstream_handle')
		plugin_handler := ctx.js_global('__vhttpd_plugin_handle')
		openai_handler := ctx.js_global('__vhttpd_openai_handle')
		has_http_handler = !http_handler.is_undefined() && http_handler.is_function()
		has_websocket_handler = !websocket_handler.is_undefined() && websocket_handler.is_function()
		has_upstream_handler = !upstream_handler.is_undefined() && upstream_handler.is_function()
		has_plugin_handler = (!plugin_handler.is_undefined() && plugin_handler.is_function())
			|| (!openai_handler.is_undefined() && openai_handler.is_function())
		http_handler.free()
		websocket_handler.free()
		upstream_handler.free()
		plugin_handler.free()
		openai_handler.free()
		if !has_http_handler && !has_websocket_handler && !has_upstream_handler
			&& !has_plugin_handler {
			return error('inproc_vjsx_executor_missing_handler')
		}
	}

	defer {
		if !owned_by_lane {
			if mut binding := module_binding_ptr { binding.close() }
		}
	}
	create_dispatcher := ctx.js_global('__vhttpd_create_http_dispatcher')
	defer { create_dispatcher.free() }
	http_exports := if binding := module_binding_ptr { binding.namespace()! } else { ctx.js_null() }
	defer { http_exports.free() }
	http_dispatcher := session.call(create_dispatcher, http_exports) or {
		return error('inproc_vjsx_executor_http_dispatcher_bind_failed:${err.msg()}')
	}
	defer { if !owned_by_lane { http_dispatcher.free() } }
	if !http_dispatcher.is_function() {
		return error('inproc_vjsx_executor_http_dispatcher_bind_failed:expected a function')
	}

	mut fast_cache := VjsxLaneFastCache.new(ctx)
	defer {
		if !owned_by_lane {
			fast_cache.free()
		}
	}
	bootstrap_turn.check()!
	memory_bytes := session.memory_usage().memory_used_size
	state.mu.@lock()
	defer {
		state.mu.unlock()
	}
	if idx < state.lane_health.len { state.lane_health[idx].published(memory_bytes) }
	state.hosts[idx] = VjsxLaneHost{
		promise_timeout_ms: config.promise_timeout_ms
		initialized:       true
		startup_completed: false
		dirty:             false
		source_signature:  source_signature
		is_module_entry:   as_module
		build_directory:   directory
		wakeup_owner:      wake_owner
		session:           session
		module_binding:    module_binding_ptr
		http_dispatcher:   http_dispatcher
		config_cache:      config_cache
		fast_cache:        fast_cache
	}
	mut published_wake_owner := unsafe { wake_owner }
	published_wake_owner.published = true
	owned_by_lane = true
	state.lanes[idx].healthy = true
	state.lanes[idx].dirty = false
	log.debug('[vhttpd] ensure_lane_host ready lane=${lane_id} idx=${idx} http=${has_http_handler} websocket=${has_websocket_handler} upstream=${has_upstream_handler} plugin=${has_plugin_handler}')
}

// Module scanning/transpilation needs the full TypeScript compiler. Keep it
// outside the long-lived execution context, which only imports prepared JS.
fn (e InProcVjsxExecutor) prepare_inproc_vjsx_module(config VjsxRuntimeFacadeConfig, temp_root string, lane_id string, execution &vjsx.RuntimeSession, as_module bool) !string {
	mut compiler := InProcVjsxRuntimeSessionFactory.new_compiler(config)
	e.attach_task_session(lane_id, compiler)
	defer {
		// Cancellation must follow the active runtime, including during bootstrap.
		e.attach_task_session(lane_id, execution)
		compiler.close()
	}
	entry := os.real_path(config.app_entry)
	if !as_module {
		if !runtimejs.is_commonjs_module(compiler.context(), entry)! { return '' }
	}
	$if windows {
		// Do not append the entire absolute project path beneath the private cache.
		// The SDK rewrites graph imports relative to this mirror base.
		base := if config.module_root.trim_space() != '' { os.real_path(config.module_root) } else { os.dir(entry) }
		return runtimejs.build_runtime_module_entry_with_mirror_base(compiler.context(), entry, true, temp_root, base)
	}
	return runtimejs.build_runtime_module_entry(compiler.context(), entry, true, temp_root)
}
