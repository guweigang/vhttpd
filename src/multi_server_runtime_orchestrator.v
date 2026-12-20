module main


import config
import server_lifecycle
import log
import time
import process_runtime
import provider
import executor
import runtime_plan

struct MultiServerAppBinding {
mut:
	listener server_lifecycle.ListenerRuntimeBinding
	app      &App @[required]
}

type AppRuntimeFactory = fn (provider.ProviderRuntimeSettings, executor.LogicExecutorRuntimePlan, config.VhttpdConfig, runtime_plan.RuntimePlan, server_lifecycle.AppRuntimeBuildConfig) &App

fn build_multi_server_apps(runtime_cfg server_lifecycle.MultiServerRuntimeConfig) []MultiServerAppBinding {
	return build_multi_server_apps_with_factory(runtime_cfg, build_app_runtime)
}

fn build_multi_server_apps_with_factory(runtime_cfg server_lifecycle.MultiServerRuntimeConfig, factory AppRuntimeFactory) []MultiServerAppBinding {
	ids := runtime_cfg.listeners.map(it.runtime_cfg.plan_listener_id)
	mut owners := map[string]&App{}
	// Allocate only real owners. Forward aliases never create a disposable App.
	for listener in runtime_cfg.listeners {
		cfg := listener.runtime_cfg
		if cfg.plan.listener_app_owner_id(cfg.plan_listener_id, ids) != cfg.plan_listener_id {
			continue
		}
		owners[cfg.plan_listener_id] = factory(cfg.provider_settings, cfg.executor_plan,
			listener.site_cfg, cfg.plan, cfg.app_build_cfg)
	}
	mut bindings := []MultiServerAppBinding{cap: runtime_cfg.listeners.len}
	for listener in runtime_cfg.listeners {
		cfg := listener.runtime_cfg
		owner_id := cfg.plan.listener_app_owner_id(cfg.plan_listener_id, ids)
		owner := owners[owner_id] or { panic('missing_app_owner:${owner_id}') }
		bindings << MultiServerAppBinding{ listener: listener, app: owner }
	}
	if runtime_cfg.listeners.len > 0 {
		assign_multi_server_relay_agents(runtime_cfg.listeners[0].runtime_cfg.plan, mut bindings)
		bind_http_forward_targets(mut bindings)
	}
	return bindings
}

fn assign_multi_server_relay_agents(plan runtime_plan.RuntimePlan, mut bindings []MultiServerAppBinding) {
	mut apps := map[string]&App{}
	mut default_owner := ''
	for binding in bindings {
		cfg := binding.listener.runtime_cfg
		id := binding.app.app_build_cfg.plan_listener_id
		apps[id] = binding.app
		if cfg.admin_enabled { default_owner = id }
	}
	mut ids := apps.keys()
	ids.sort()
	if ids.len == 0 { return }
	if default_owner == '' { default_owner = ids[0] }
	mut relay_owners := map[string]&App{}
	mut engine_owners := map[string]&App{}
	for id in ids {
		owner := apps[id] or { continue }
		for rule in runtime_routes_from_plan(plan, id) {
			if rule.engine_id != '' && rule.engine_id !in engine_owners { engine_owners[rule.engine_id] = owner }
		}
	}
	// Leases are instance-wide. Dispatch still uses the socket's Relay owner
	// and the application engine's data-plane owner.
	root_owner := apps[default_owner] or { return }
	lease_registry := root_owner.takeovers
	for relay_id, agent in plan.relays {
		if agent.mode == 'hub' {
			if ingress := agent.ingress {
				available := bindings.map(it.listener.runtime_cfg.plan_listener_id)
				owner_id := plan.listener_app_owner_id(ingress.id, available)
				if owner := apps[owner_id] { relay_owners[relay_id] = owner }
			}
			continue
		}
		if agent.mode != 'agent' { continue }
		mut owner := default_owner
		for pipeline in plan.pipelines {
			if pipeline.ingress.str() != 'relay:${relay_id}' || pipeline.egress.domain != .adapter {
				continue
			}
			adapter := plan.adapters[pipeline.egress.id] or { continue }
			if adapter.kind != 'debug-http' { continue }
			engine := adapter.engine or { continue }
			// The receiver must execute on an App that already runs the
			// engine for ordinary HTTP. The control listener may be separate.
			for id in ids {
				if runtime_routes_from_plan(plan, id).any(it.engine_id == engine.id) {
					owner = id
					break
				}
			}
			break
		}
		relay_owners[relay_id] = apps[owner] or { continue }
	}
	for _, mut app in apps {
		app.relay_agent_owners = relay_owners
		app.takeover_engine_owners = engine_owners
		app.takeovers = lease_registry
		app.proxy_buffers = root_owner.proxy_buffers
	}
}

fn start_multi_server_apps(mut bindings []MultiServerAppBinding) {
	unique := unique_app_runtime_bindings(bindings.map(RuntimeShutdownBinding{ app: it.app, cfg: it.listener.runtime_cfg }))
	for binding in unique {
		mut app := binding.app
		start_server_runtime(mut app, binding.cfg)
	}
}

fn run_multi_server(args []string, cfg config.VhttpdConfig) ! {
	log.debug('[vhttpd] run_multi_server: resolving multi-server config')
	runtime_cfg := server_lifecycle.resolve_multi_server_runtime_config(args, cfg) or {
		log.error('multi server runtime config resolve failed: ${err}')
		return err
	}
	if runtime_cfg.single_mode {
		log.debug('[vhttpd] run_multi_server: fallback to single mode')
		run_single_server_with_config(cfg, runtime_cfg.listeners[0].runtime_cfg)!
		return
	}
	mut transferred := false
	defer { if !transferred { runtime_cfg.close_untransferred_executors() } }
	if runtime_cfg.listeners.len == 0 {
		msg := 'multi server runtime start failed: no listeners configured'
		log.error(msg)
		return error(msg)
	}
	for binding in runtime_cfg.listeners { preflight_server_bind(binding.runtime_cfg)! }
	process_runtime.acquire_pid_files(runtime_cfg.listeners.map(it.runtime_cfg.pid_file))!
	defer { process_runtime.close_pid_files() }
	mut apps := build_multi_server_apps(runtime_cfg)
	transferred = true
	configure_managed_tls(apps.map(RuntimeShutdownBinding{ app: it.app, cfg: it.listener.runtime_cfg })) or {
		shutdown_multi_server_apps(mut apps)
		return err
	}
	log.debug('[vhttpd] run_multi_server: apps built count=${apps.len}')
	for i in 0 .. apps.len {
		register_active_runtime(apps[i].app, apps[i].listener.runtime_cfg)
	}
	defer {
		if !active_runtime_is_shutting_down() {
			shutdown_multi_server_apps(mut apps)
		}
	}
	start_multi_server_apps(mut apps)
	// Keep a real accept loop on the main thread regardless of listener ID order.
	mut network := apps.filter(it.listener.runtime_cfg.binds_data_socket())
	if network.len == 0 {
		// An environment may have only an admin socket and staged internal apps.
		for !active_runtime_is_shutting_down() { time.sleep(50 * time.millisecond) }
	} else {
		for i in 0 .. network.len - 1 {
			mut app_ref := network[i].app
			spawn serve_server_runtime(mut app_ref, network[i].listener.runtime_cfg)
		}
		mut last_app := network.last().app
		serve_server_runtime(mut last_app, network.last().listener.runtime_cfg)
	}
	wait_for_active_runtime_shutdown()
}

fn shutdown_multi_server_apps(mut bindings []MultiServerAppBinding) {
	shutdown_runtime_bindings(bindings.map(RuntimeShutdownBinding{ app: it.app, cfg: it.listener.runtime_cfg })) or {
		log.error('App shutdown failed: ${err}')
	}
}
