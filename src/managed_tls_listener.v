module main

import executor
import json2 as json
import os
import server_lifecycle
import sync
import time

@[heap]
struct ManagedTlsListener {
	config server_lifecycle.ServerRuntimeConfig
	named  map[string]executor.TlsManagedTarget
mut:
	mu         sync.Mutex
	activation sync.Mutex
	serving    bool
	requested  bool
	starting   bool
	stopping   bool
	last_error string
	live       ?&TlsCertificateListener
	published  map[string]ManagedTlsCredentials
}

fn configure_managed_tls(bindings []RuntimeShutdownBinding) ! {
	mut targets := map[string]&ManagedTlsListener{}
	for binding in bindings {
		cfg := binding.cfg
		if cfg.tls_activation == '' { continue }
		if !supports_tls_reload() {
			return error('managed TLS requires OpenSSL listener reload support')
		}
		mut app := binding.app
		mut names := map[string]executor.TlsManagedTarget{}
		mut published := map[string]ManagedTlsCredentials{}
		if listener := cfg.plan.listeners[cfg.plan_listener_id] {
			for certificate in listener.tls.certificates {
				files := executor.TlsManagedTarget{
					cert:  certificate.cert
					key:   certificate.cert_key
					hosts: certificate.hosts.map(it.to_lower())
				}
				for host in files.hosts {
					names[host] = files
				}
				// Publish an existing bundle only if it covers the whole SNI group.
				pair := read_managed_tls_credentials(files) or { continue }
				for host in files.hosts {
					published[host] = pair
				}
			}
		}
		target := &ManagedTlsListener{ config: cfg, named: names, published: published }
		targets[cfg.plan_listener_id] = target
		app.lifecycle.managed_tls['${cfg.host}:${cfg.port}'] = target
	}
	if targets.len == 0 { return }
	mut configured := map[string]voidptr{}
	for binding in bindings {
		app := binding.app
		mut engines := [app.engines.primary.logic_executor]
		for _, worker in app.engines.additional {
			engines << worker.logic_executor
		}
		for logic in engines {
			if logic is executor.InProcVjsxExecutor {
				engine_id := logic.engine_id()
				mut allowed := map[string]&ManagedTlsListener{}
				for id, target in targets {
					if target.config.tls_managed_by == engine_id {
						allowed[id] = target
						identity := voidptr(logic.state)
						if previous := configured[id] {
							if previous != identity {
								return error('managed TLS listener ${id} has multiple vjsx owner instances')
							}
						}
						configured[id] = identity
					}
				}
				if allowed.len == 0 { continue }
				logic.set_tls_management(fn [allowed] (request executor.TlsManagementRequest) !string {
					mut target := allowed[request.listener] or { return error('tls_activation_forbidden') }
					if request.check_readiness {
						target.mu.@lock()
						ready := target.serving && !target.stopping
						target.mu.unlock()
						return ready.str()
					}
					if request.list_targets { return json.encode(target.named) }
					target.activate(request.host)!
					return ''
				})
			}
		}
	}
	for id in targets.keys() {
		if id !in configured {
			return error('managed TLS listener ${id} has no running vjsx owner')
		}
	}
}

fn read_managed_tls_credentials(files executor.TlsManagedTarget) !ManagedTlsCredentials {
	cert := os.read_file(files.cert)!
	key := if files.key == files.cert { cert } else { os.read_file(files.key)! }
	for host in files.hosts {
		managed_tls_credentials(host, cert, key)!
	}
	return ManagedTlsCredentials{cert: cert, key: key}
}

fn (mut target ManagedTlsListener) activate(hostname string) ! {
	target.activation.@lock()
	defer { target.activation.unlock() }
	if target.named.len == 0 {
		if hostname != '' { return error('tls_activation_unknown_hostname') }
		target.activate_prepared()!
		return
	}
	host := hostname.to_lower()
	files := target.named[host] or { return error('tls_activation_unknown_hostname') }
	pair := read_managed_tls_credentials(files)!
	target.mu.@lock()
	previous := target.published.clone()
	for name in files.hosts {
		target.published[name] = pair
	}
	target.mu.unlock()
	target.activate_prepared() or {
		target.mu.@lock()
		target.published = previous.clone()
		target.mu.unlock()
		return err
	}
}

// Management-plane reloads share the publication lock with the authorized App.
fn (mut target ManagedTlsListener) reload_published(listener &TlsCertificateListener) ! {
	target.activation.@lock()
	defer { target.activation.unlock() }
	listener.reload()!
}

fn (mut target ManagedTlsListener) activate_prepared() ! {
	target.mu.@lock()
	if target.stopping {
		target.mu.unlock()
		return error('tls_listener_stopping')
	}
	if listener := target.live {
		target.mu.unlock()
		if target.named.len == 0 { validate_tls_certificate_time(target.config.ssl_cert)! }
		listener.reload()!
		return
	}
	// A bind already in progress may have built its context before this
	// hostname's credentials were staged. Refresh once it publishes the handle.
	reload_after_bind := target.starting && target.named.len > 0
	target.last_error = ''
	if !target.starting { target.requested = true }
	target.mu.unlock()

	deadline := time.sys_mono_now() + u64(5 * time.second)
	for time.sys_mono_now() < deadline {
		target.mu.@lock()
		active := target.live
		failure := target.last_error
		stopping := target.stopping
		target.mu.unlock()
		if stopping { return error('tls_listener_stopping') }
		if listener := active {
			if reload_after_bind { listener.reload()! }
			return
		}
		if failure != '' { return error(failure) }
		time.sleep(10 * time.millisecond)
	}
	return error('tls_listener_activation_timeout')
}

fn (mut target ManagedTlsListener) serve(mut app App) {
	cfg := target.config
	target.mu.@lock()
	target.serving = true
	mut existing := if target.named.len > 0 {
		target.published.len > 0
	} else {
		os.is_file(cfg.ssl_cert) && os.is_file(cfg.ssl_cert_key)
	}
	target.mu.unlock()
	mut pending_reported := false
	for {
		target.mu.@lock()
		if target.stopping {
			target.mu.unlock()
			return
		}
		start := existing || target.requested
		if start {
			target.requested = false
			target.starting = true
		}
		target.mu.unlock()
		if !start {
			if !pending_reported {
				app.emit('listener.tls.pending_certificate', {
					'listener': cfg.plan_listener_id
					'address':  '${cfg.host}:${cfg.port}'
				})
				pending_reported = true
			}
			time.sleep(50 * time.millisecond)
			continue
		}
		existing = false
		pending_reported = false
		mut failure := ''
		if target.named.len > 0 {
			target.serve_named(mut app) or { failure = err.msg() }
		} else {
			validate_tls_certificate_time(cfg.ssl_cert) or { failure = err.msg() }
			if failure == '' {
				serve_tls_listener(mut app, cfg) or { failure = err.msg() }
			}
		}
		target.mu.@lock()
		target.live = none
		target.starting = false
		target.last_error = if failure == '' { 'tls_listener_stopped' } else { failure }
		target.mu.unlock()
		if failure != '' { report_server_runtime_failure(mut app, failure) }
	}
}

fn (mut target ManagedTlsListener) serve_named(mut app App) ! {
	config := managed_sni_listener_config(mut target)!
	serve_tls_listener_with_config(mut app, target.config, config)!
}
