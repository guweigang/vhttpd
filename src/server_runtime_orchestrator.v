module main

import log
import memidle
import net
import net.openssl
import os
import runtime
import veb
import server_lifecycle

fn preflight_bind_addr(addr string) ! {
	mut listener := net.listen_tcp(if addr.starts_with('[') { .ip6 } else { .ip }, addr) or {
		return error('bind preflight failed for ${addr}: ${err.msg()}')
	}
	listener.close() or {}
}

fn preflight_server_bind(runtime_cfg server_lifecycle.ServerRuntimeConfig) ! {
	if !runtime_cfg.binds_data_socket() {
		return
	}
	host := runtime_cfg.host.trim_space()
	port := runtime_cfg.port
	if port <= 0 {
		return error('bind preflight failed: invalid port ${port}')
	}
	if runtime_cfg.ssl_enabled {
		tls_listener_config(runtime_cfg)!
		if runtime_cfg.tls_activation == '' {
			if listener := runtime_cfg.plan.listeners[runtime_cfg.plan_listener_id] {
				for certificate in listener.tls.certificates {
					if !os.is_file(certificate.cert) || !os.is_file(certificate.cert_key) {
						return error('https preflight failed: missing SNI certificate or key for ${certificate.hosts.join(", ")}')
					}
				}
			}
		}
		if runtime_cfg.ssl_cert.trim_space() == '' {
			return error('https preflight failed: missing ssl cert')
		}
		if runtime_cfg.ssl_cert_key.trim_space() == '' {
			return error('https preflight failed: missing ssl cert key')
		}
		if runtime_cfg.tls_activation == '' && !os.is_file(runtime_cfg.ssl_cert) {
			return error('https preflight failed: ssl cert not found: ${runtime_cfg.ssl_cert}')
		}
		if runtime_cfg.tls_activation == '' && !os.is_file(runtime_cfg.ssl_cert_key) {
			return error('https preflight failed: ssl cert key not found: ${runtime_cfg.ssl_cert_key}')
		}
	}
	mut addrs := []string{}
	addrs = preflight_server_bind_addrs(host, port)
	for addr in addrs {
		preflight_bind_addr(addr)!
	}
}

fn preflight_server_bind_addrs(host string, port int) []string {
	if host.trim_space() == '' {
		return ['0.0.0.0:${port}']
	}
	normalized := host.trim_space()
	return [if normalized.contains(':') && !normalized.starts_with('[') {
		'[${normalized}]:${port}'
	} else {
		'${normalized}:${port}'
	}]
}

fn start_server_runtime(mut app App, runtime_cfg server_lifecycle.ServerRuntimeConfig) {
	app.lifecycle.start(mut app, runtime_cfg)
}

fn (mut lifecycle ProcessLifecycle) start(mut app App, runtime_cfg server_lifecycle.ServerRuntimeConfig) {
	memidle.begin()
	defer { memidle.end() }
	memidle.start()
	if !lifecycle.shutdown.begin_start() { return }
	defer { lifecycle.shutdown.end_start() }
	log.debug('[vhttpd] start_server_runtime: initializing app runtime site=${runtime_cfg.site_id}')
	TransportStartupRuntime.initialize(mut app, runtime_cfg.internal_admin_socket)
	lifecycle.internal_admin.start(mut app, runtime_cfg.internal_admin_socket) or {
		app.emit('internal_admin.error', {
			'socket': runtime_cfg.internal_admin_socket
			'error':  err.msg()
		})
	}
	ProviderStartupRuntime.initialize(mut app)
	scheme := server_runtime_scheme(runtime_cfg)
	lifecycle.data_plane_scheme = scheme
	apply_runtime_scheme_to_worker_envs(mut app, scheme)
	log.debug('[vhttpd] start_server_runtime: starting executor lifecycle')
	port := app.build_engine_lifecycle_port()
	mut facade := app.as_facade()
	app.engines.start(runtime_cfg.executor_plan.lifecycle, port, mut facade)

	log.debug('[vhttpd] start_server_runtime: mounting assets')
	AssetStartupRuntime.mount(mut app)
	log.debug('[vhttpd] start_server_runtime: installing middleware')
	AssetStartupRuntime.install_middleware(mut app)
	ControlPlaneStartupRuntime.emit_server_started(mut app, scheme, runtime_cfg.host,
		runtime_cfg.port, runtime_cfg.admin_enabled, runtime_cfg.admin_host, runtime_cfg.admin_port)
	log.debug('[vhttpd] start_server_runtime: starting admin plane')
	ControlPlaneStartupRuntime.start_admin_plane(mut app, runtime_cfg.admin_enabled,
		runtime_cfg.admin_host, runtime_cfg.admin_port, runtime_cfg.admin_token)
	log.debug('[vhttpd] start_server_runtime: starting upstream providers')
	ProviderStartupRuntime.start_upstreams(mut app)
	remote_control_note_startup()
	app.mu.@lock()
	lifecycle.startup_ready = !app.engines.startup_failed
	app.mu.unlock()
	AssetStartupRuntime.log_endpoint(app)
	TransportStartupRuntime.log_endpoints(app)
	if runtime_cfg.is_internal_listener() {
		log.info('[vhttpd] Data Plane: internal listener:' + runtime_cfg.plan_listener_id)
	} else {
		log.info('[vhttpd] Data Plane: ${scheme}://${runtime_cfg.host}:${runtime_cfg.port}/')
	}
}

fn apply_runtime_scheme_to_worker_envs(mut app App, scheme string) {
	apply_runtime_scheme_to_engine_runtime(mut app.engines, scheme)
}

fn apply_runtime_scheme_to_engine_runtime(mut engines EngineRuntime, scheme string) {
	engines.apply_scheme(scheme)
}

fn serve_server_runtime(mut app App, runtime_cfg server_lifecycle.ServerRuntimeConfig) {
	if !runtime_cfg.binds_data_socket() {
		return
	}
	if mut target := app.lifecycle.managed_tls['${runtime_cfg.host}:${runtime_cfg.port}'] {
		target.serve(mut app)
		return
	}
	if server_runtime_scheme(runtime_cfg) == 'https' {
		serve_tls_listener(mut app, runtime_cfg) or { report_server_runtime_failure(mut app, err.msg()) }
		return
	}
	mut owner := app.lifecycle.http
	mut run := owner.reserve('${runtime_cfg.host}:${runtime_cfg.port}') or { return }
	install_http_ingress_admission(mut app)
	owner.serve(mut run, fn [mut app, runtime_cfg] () {
		veb.run_at[App, Context](mut app,
			host:                 runtime_cfg.host
			port:                 runtime_cfg.port
			family:               if runtime_cfg.host.contains(':') { .ip6 } else { .ip }
			nr_workers:           runtime.nr_jobs()
			http_workers:         runtime_cfg.plan.listeners[runtime_cfg.plan_listener_id].http_workers
			show_startup_message: false
		) or { report_server_runtime_failure(mut app, err.msg()) }
	})
}

fn serve_tls_listener(mut app App, runtime_cfg server_lifecycle.ServerRuntimeConfig) ! {
	config := tls_listener_config(runtime_cfg)!
	serve_tls_listener_with_config(mut app, runtime_cfg, config)!
}

fn serve_tls_listener_with_config(mut app App, runtime_cfg server_lifecycle.ServerRuntimeConfig, config openssl.SSLConnectConfig) ! {
	veb.run_at[App, Context](mut app,
		host:                 runtime_cfg.host
		port:                 runtime_cfg.port
		family:               if runtime_cfg.host.contains(':') { .ip6 } else { .ip }
		nr_workers:           runtime.nr_jobs()
		show_startup_message: false
		ssl_config:           config
	)!
}

fn report_server_runtime_failure(mut app App, err_msg string) {
	app.emit('server.failed', {
		'pid':   '${os.getpid()}'
		'error': err_msg
	})
	log.error('server failed: ${err_msg}')
}

fn server_runtime_scheme(runtime_cfg server_lifecycle.ServerRuntimeConfig) string {
	if runtime_cfg.ssl_enabled && runtime_cfg.ssl_cert.trim_space() != ''
		&& runtime_cfg.ssl_cert_key.trim_space() != '' {
		return 'https'
	}
	return 'http'
}

fn supports_tls_reload() bool {
	return has_tls_reload[openssl.SSLListener]()
}

fn has_tls_reload[T]() bool {
	$for method in T.methods {
		$if method.name == 'reload_certificate' { return true }
	}
	return false
}
