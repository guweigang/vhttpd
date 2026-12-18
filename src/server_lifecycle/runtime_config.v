module server_lifecycle

import config
import os
import admin
import executor
import provider
import runtime_plan

pub struct AppRuntimeBuildConfig {
pub:
	plan_listener_id              string
	event_log                     string
	internal_admin_socket         string
	admin_enabled                 bool
	admin_token                   string
	assets_enabled                bool
	assets_prefix                 string
	assets_root                   string
	assets_root_real              string
	assets_cache_control          string
	worker_read_timeout_ms        int
	worker_restart_backoff_ms     int
	worker_restart_backoff_max_ms int
	worker_max_requests           int
	worker_queue_capacity         int
	worker_queue_timeout_ms       int
	workdir                       string
}

pub struct ServerRuntimeConfig {
pub:
	plan                  runtime_plan.RuntimePlan
	plan_listener_id      string
	listener_id           string
	site_id               string
	host                  string
	port                  int
	ssl_enabled           bool
	ssl_cert              string
	ssl_cert_key          string
	tls_activation string
	tls_managed_by string
	serve_data_plane      bool
	pid_file              string
	admin_enabled         bool
	admin_host            string
	admin_port            int
	admin_token           string
	internal_admin_socket string
	provider_settings     provider.ProviderRuntimeSettings
	executor_plan         executor.LogicExecutorRuntimePlan
	app_build_cfg         AppRuntimeBuildConfig
}

pub fn (cfg ServerRuntimeConfig) is_internal_listener() bool {
	return cfg.plan.listeners[cfg.plan_listener_id].transport == 'internal'
}

pub fn (cfg ServerRuntimeConfig) binds_data_socket() bool {
	return cfg.serve_data_plane && !cfg.is_internal_listener()
}

pub fn ServerRuntimeConfig.resolve(args []string, cfg config.VhttpdConfig) !ServerRuntimeConfig {
	plan := config.load_runtime_plan_or_compile_config(args, cfg)!
	plan_listener_id := plan.first_listener_id_or_default()
	listener := plan.listener_or_default(plan_listener_id) or { runtime_plan.ListenerPlan{} }
	host_fallback := if listener.host.trim_space() != '' { listener.host } else { cfg.server.host }
	port_fallback := if listener.port > 0 { listener.port } else { cfg.server.port }
	host := config.CliArgs.string_or(args, '--host', host_fallback)
	port := config.CliArgs.int_or(args, '--port', port_fallback)
	ssl := server_ssl_config_from_plan_listener(listener, cfg.server.ssl)
	return ServerRuntimeConfig.resolve_for_target_with_plan(args, cfg, '', '', host, port, ssl,
		true, plan, plan_listener_id)
}

pub fn ServerRuntimeConfig.resolve_for_target(args []string, cfg config.VhttpdConfig, listener_id string, site_id string, host string, port int, ssl config.ServerSslConfig, admin_enabled_override bool) !ServerRuntimeConfig {
	plan := config.load_runtime_plan_or_compile_config(args, cfg)!
	return ServerRuntimeConfig.resolve_for_target_with_plan(args, cfg, listener_id, site_id, host,
		port, ssl, admin_enabled_override, plan, 'default')
}

pub fn ServerRuntimeConfig.resolve_for_target_with_plan(args []string, cfg config.VhttpdConfig, listener_id string, site_id string, host string, port int, ssl config.ServerSslConfig, admin_enabled_override bool, plan runtime_plan.RuntimePlan, plan_listener_id string) !ServerRuntimeConfig {
	resolved_plan := config.runtime_plan_apply_cli_overrides(args, cfg, plan, plan_listener_id)
	executor_plan := executor.LogicExecutorRuntimePlan.resolve_from_plan(args, cfg, resolved_plan,
		plan_listener_id)!
	mut transferred := false
	defer { if !transferred { executor_plan.executor.close() } }
	result := resolve_server_runtime_target(args, cfg, listener_id, site_id, host, port, ssl,
		admin_enabled_override, resolved_plan, plan_listener_id, executor_plan)!
	transferred = true
	return result
}

// The caller explicitly supplies the executor owner; aliases borrow the same
// resolved plan without constructing a second set of lane workers.
fn resolve_server_runtime_target(args []string, cfg config.VhttpdConfig, listener_id string, site_id string, host string, port int, ssl config.ServerSslConfig, admin_enabled_override bool, resolved_plan runtime_plan.RuntimePlan, plan_listener_id string, executor_plan executor.LogicExecutorRuntimePlan) !ServerRuntimeConfig {
	event_log := config.CliArgs.string_or(args, '--event-log', plan_event_log(resolved_plan,
		cfg.files.event_log))
	pid_file := config.CliArgs.string_or(args, '--pid-file', plan_pid_file(resolved_plan,
		cfg.files.pid_file))
	engine := resolved_plan.listener_fallback_engine(plan_listener_id) or {
		runtime_plan.EnginePlan{}
	}
	worker_read_timeout_ms := config.CliArgs.int_or(args, '--worker-read-timeout-ms', plan_worker_int_option(engine,
		'read_timeout_ms', cfg.worker.read_timeout_ms))
	worker_restart_backoff_ms := config.CliArgs.int_or(args, '--worker-restart-backoff-ms', plan_worker_int_option(engine,
		'restart_backoff_ms', cfg.worker.restart_backoff_ms))
	worker_restart_backoff_max_ms := config.CliArgs.int_or(args, '--worker-restart-backoff-max-ms', plan_worker_int_option(engine,
		'restart_backoff_max_ms', cfg.worker.restart_backoff_max_ms))
	worker_max_requests := config.CliArgs.int_or(args, '--worker-max-requests', plan_worker_int_option(engine,
		'max_requests', cfg.worker.max_requests))
	worker_queue_capacity := config.CliArgs.int_or(args, '--worker-queue-capacity', plan_worker_int_option(engine,
		'queue_capacity', cfg.worker.queue_capacity))
	worker_queue_timeout_ms := config.CliArgs.int_or(args, '--worker-queue-timeout-ms', plan_worker_int_option(engine,
		'queue_timeout_ms', cfg.worker.queue_timeout_ms))
	assets_cfg := assets_runtime_from_plan(resolved_plan, plan_listener_id, cfg.assets)
	assets_enabled := assets_cfg.enabled
	assets_prefix := assets_cfg.prefix
	assets_root := assets_cfg.root
	assets_root_real := if assets_root.trim_space() == '' { '' } else { os.real_path(assets_root) }
	assets_cache_control := assets_cfg.cache_control
	plan_admin_listener_value := plan_admin_listener_plan(resolved_plan)
	admin_host_arg := config.CliArgs.string_or(args, '--admin-host', cfg.admin.host).trim_space()
	admin_port := config.CliArgs.int_or(args, '--admin-port', plan_admin_port(resolved_plan,
		cfg.admin.port))
	admin_token := config.CliArgs.string_or(args, '--admin-token', plan_admin_token(resolved_plan,
		cfg.admin.token))
	admin_enabled := admin_enabled_override && admin_port > 0
	admin_host := if admin_host_arg == '' {
		if plan_admin_listener_value.host.trim_space() == '' {
			'127.0.0.1'
		} else {
			plan_admin_listener_value.host
		}
	} else {
		admin_host_arg
	}
	ssl_cert := config.CliArgs.string_or(args, '--ssl-cert', ssl.cert)
	ssl_cert_key := config.CliArgs.string_or(args, '--ssl-key', ssl.cert_key)
	ssl_enabled := resolved_plan.listeners[plan_listener_id].transport != 'internal'
		&& (ssl.enabled || (ssl_cert.trim_space() != '' && ssl_cert_key.trim_space() != ''))
	provider_settings := provider.ProviderRuntimeSettings.resolve(args, cfg)
	workdir := os.getwd()
	socket_label := if listener_id != '' {
		listener_id
	} else if site_id != '' {
		site_id
	} else {
		''
	}
	internal_admin_socket := prepare_server_runtime_files_for_label(event_log, pid_file,
		socket_label)!
	return ServerRuntimeConfig{
		plan:                  resolved_plan
		plan_listener_id:      plan_listener_id
		listener_id:           listener_id
		site_id:               site_id
		host:                  host
		port:                  port
		ssl_enabled:           ssl_enabled
		ssl_cert:              ssl_cert
		ssl_cert_key:          ssl_cert_key
		tls_activation: ssl.activation
		tls_managed_by: ssl.managed_by
		serve_data_plane:      !plan_listener_is_control_listener(resolved_plan, plan_listener_id)
		pid_file:              pid_file
		admin_enabled:         admin_enabled
		admin_host:            admin_host
		admin_port:            admin_port
		admin_token:           admin_token
		internal_admin_socket: internal_admin_socket
		provider_settings:     provider_settings
		executor_plan:         executor_plan
		app_build_cfg:         AppRuntimeBuildConfig{
			plan_listener_id:              plan_listener_id
			event_log:                     event_log
			internal_admin_socket:         internal_admin_socket
			admin_enabled:                 admin_enabled
			admin_token:                   admin_token
			assets_enabled:                assets_enabled
			assets_prefix:                 assets_prefix
			assets_root:                   assets_root
			assets_root_real:              assets_root_real
			assets_cache_control:          assets_cache_control
			worker_read_timeout_ms:        worker_read_timeout_ms
			worker_restart_backoff_ms:     worker_restart_backoff_ms
			worker_restart_backoff_max_ms: worker_restart_backoff_max_ms
			worker_max_requests:           worker_max_requests
			worker_queue_capacity:         worker_queue_capacity
			worker_queue_timeout_ms:       worker_queue_timeout_ms
			workdir:                       workdir
		}
	}
}

pub fn normalize_assets_prefix(raw string) string {
	mut prefix := raw.trim_space()
	if prefix == '' {
		return '/assets'
	}
	if !prefix.starts_with('/') {
		prefix = '/${prefix}'
	}
	for prefix.len > 1 && prefix.ends_with('/') {
		prefix = prefix[..prefix.len - 1]
	}
	return prefix
}

fn plan_event_log(plan runtime_plan.RuntimePlan, fallback string) string {
	return if plan.observability.event_log.trim_space() != '' {
		plan.observability.event_log
	} else {
		fallback
	}
}

fn plan_pid_file(plan runtime_plan.RuntimePlan, fallback string) string {
	return if plan.server.pid_file.trim_space() != '' { plan.server.pid_file } else { fallback }
}

fn plan_admin_token(plan runtime_plan.RuntimePlan, fallback string) string {
	return if plan.control.token.trim_space() != '' { plan.control.token } else { fallback }
}

fn plan_admin_port(plan runtime_plan.RuntimePlan, fallback int) int {
	if listener := plan_admin_listener(plan) {
		if listener.port > 0 {
			return listener.port
		}
	}
	return fallback
}

fn plan_admin_listener_plan(plan runtime_plan.RuntimePlan) runtime_plan.ListenerPlan {
	return plan_admin_listener(plan) or { runtime_plan.ListenerPlan{} }
}

fn plan_admin_listener(plan runtime_plan.RuntimePlan) ?runtime_plan.ListenerPlan {
	if control_listener := plan.control.listener {
		if control_listener.domain == .listener {
			if listener := plan.listeners[control_listener.id] {
				return listener
			}
		}
	}
	return none
}

fn plan_listener_is_control_listener(plan runtime_plan.RuntimePlan, listener_id string) bool {
	if control_listener := plan.control.listener {
		return control_listener.domain == .listener && control_listener.id == listener_id
	}
	return false
}

fn plan_worker_int_option(engine runtime_plan.EnginePlan, key string, fallback int) int {
	value := engine.options.ints[key]
	return if value > 0 { value } else { fallback }
}

fn server_ssl_config_from_plan_listener(listener runtime_plan.ListenerPlan, fallback config.ServerSslConfig) config.ServerSslConfig {
	if !listener.tls.enabled && listener.tls.cert.trim_space() == ''
		&& listener.tls.cert_key.trim_space() == '' && listener.tls.activation == ''
		&& listener.tls.managed_by == '' {
		return fallback
	}
	first := listener.tls.certificates[0] or { runtime_plan.TlsCertificatePlan{} }
	use_first := listener.tls.cert == '' && listener.tls.cert_key == '' && listener.tls.certificates.len > 0
	return config.ServerSslConfig{
		activation: listener.tls.activation
		managed_by: listener.tls.managed_by
		enabled:  listener.tls.enabled
		cert:     if use_first { first.cert } else { listener.tls.cert }
		cert_key: if use_first { first.cert_key } else { listener.tls.cert_key }
	}
}

fn assets_runtime_from_plan(plan runtime_plan.RuntimePlan, listener_id string, fallback config.AssetsConfig) config.AssetsRuntime {
	adapter, prefix := assets_adapter_from_plan(plan, listener_id) or {
		return config.AssetsRuntime{
			enabled:       fallback.enabled
			prefix:        normalize_assets_prefix(fallback.prefix)
			root:          fallback.root
			cache_control: fallback.cache_control
		}
	}
	return config.AssetsRuntime{
		enabled:       true
		prefix:        normalize_assets_prefix(prefix)
		root:          adapter.options.strings['root']
		cache_control: assets_cache_control_from_plan(plan, listener_id, fallback.cache_control)
	}
}

fn assets_adapter_from_plan(plan runtime_plan.RuntimePlan, listener_id string) ?(runtime_plan.AdapterPlan, string) {
	for pipeline in plan.listener_pipelines(listener_id) {
		if pipeline.egress.domain != .adapter {
			continue
		}
		adapter := plan.adapters[pipeline.egress.id] or { continue }
		if adapter.kind != 'static'
			|| (!pipeline.id.ends_with('_assets') && !adapter.id.ends_with('/assets')) {
			continue
		}
		prefix := if pipeline.match.paths.len > 0 { pipeline.match.paths[0] } else { '/assets' }
		return adapter, prefix
	}
	return none
}

fn assets_cache_control_from_plan(plan runtime_plan.RuntimePlan, listener_id string, fallback string) string {
	for pipeline in plan.listener_pipelines(listener_id) {
		if !pipeline.id.ends_with('_assets') {
			continue
		}
		for policy_ref in pipeline.policies {
			policy := plan.policies[policy_ref.id] or { continue }
			if policy.category == 'cache' && policy.options.strings['cache_control'] != '' {
				return policy.options.strings['cache_control']
			}
		}
	}
	return fallback
}

// Configuration resolution prepares directories only; the process owner creates
// PID files after every listener has passed bind preflight.
pub fn prepare_server_runtime_files_for_label(event_log string, pid_file string, socket_label string) !string {
	os.mkdir_all(os.dir(event_log))!
	os.mkdir_all(os.dir(pid_file))!
	return admin.AdminState.default_socket_for(socket_label)
}
