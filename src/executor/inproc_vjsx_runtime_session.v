module executor

import config as app_config
import log
import os
import vjsx
import vjsx.runtimejs

struct InProcVjsxRuntimeSessionFactory {}

struct InProcVjsxRuntimeProfileLog {}

// QuickJS adjusts this trigger after automatic collections. Leave at least
// half the heap for allocation bursts, even on a small application lane.
fn vjsx_initial_gc_bytes(setting string, memory_mb int) uint {
	requested := setting.int()
	mb := if requested > 4 && requested <= 64 && requested <= memory_mb / 2
		&& requested.str() == setting { requested } else { 4 }
	return uint(mb) * 1024 * 1024
}

// Module preparation needs the TypeScript bridge, not the application's host
// modules. Native callbacks installed by those modules must not keep a temporary
// compiler context alive after compilation.
fn InProcVjsxRuntimeSessionFactory.new_compiler(config VjsxRuntimeFacadeConfig) &vjsx.RuntimeSession {
	mut session := vjsx.new_runtime_session(vjsx.ContextConfig{
		asset_root: VjsxHostLoader.asset_root()
	})
	session.context().set_runtime_profile(if config.runtime_profile == '' {
		'script'
	} else {
		config.runtime_profile
	})
	return &session
}

fn InProcVjsxRuntimeSessionFactory.new(config VjsxRuntimeFacadeConfig) !&vjsx.RuntimeSession {
	mut routes := &LiveEgress{}
	routes.refresh(config.variables)
	return InProcVjsxRuntimeSessionFactory.new_with_routes(config, routes)
}

fn InProcVjsxRuntimeSessionFactory.new_with_routes(config VjsxRuntimeFacadeConfig, routes &LiveEgress) !&vjsx.RuntimeSession {
	app_config.validate_vjsx_limits(config.execution_timeout_ms, config.promise_timeout_ms, config.memory_limit_mb)!
	asset_root := VjsxHostLoader.asset_root()
	transport := routes.transport()
	session_value := match config.runtime_profile {
		'', 'script' {
			runtimejs.new_script_runtime_session(vjsx.ContextConfig{}, vjsx.ScriptRuntimeConfig{
				fs_roots:     config.fs_roots()
				fetch_config: transport
				process_args: [config.app_entry]
				asset_root:   asset_root
			})
		}
		'node' {
			runtimejs.new_node_runtime_session(vjsx.ContextConfig{}, vjsx.NodeRuntimeConfig{
				fs_roots:     config.fs_roots()
				fetch_config: transport
				process_args: [config.app_entry]
				asset_root:   asset_root
			})
		}
		else {
			return error('inproc_vjsx_executor_unsupported_runtime_profile:${config.runtime_profile}')
		}
	}

	// Keep the RuntimeSession on the heap; lane hosts outlive ensure_lane_host().
	mut session := session_value
	$if vjsx_host_profile ? {
		if C.vh_install_host_probe(session.context().ref_ptr()) < 0 {
			session.close()
			return error('vjsx_host_probe_failed')
		}
	}
	// The native fetch deadline is scheduled via setTimeout in both profiles.
	if config.runtime_profile in ['', 'script'] && config.enable_network {
		session.context().try_install_timer_globals() or {
			session.close()
			return err
		}
	}
	memory_mb := if config.memory_limit_mb > 0 { config.memory_limit_mb } else { 128 }
	session.configure_engine_limits(
		gc_threshold_bytes: vjsx_initial_gc_bytes(os.getenv('VHTTPD_VJSX_INITIAL_GC_MB'), memory_mb)
		memory_limit_bytes: uint(memory_mb) * 1024 * 1024
		default_turn_timeout_ms: if config.execution_timeout_ms > 0 { u64(config.execution_timeout_ms) } else { u64(default_vjsx_timeout_ms) }
	)
	return &session
}

fn InProcVjsxRuntimeProfileLog.kind_name(kind vjsx.RuntimeProfileKind) string {
	return match kind {
		.unknown { 'unknown' }
		.runtime_minimal { 'runtime_minimal' }
		.script { 'script' }
		.node_minimal { 'node_minimal' }
		.node { 'node' }
	}
}

fn InProcVjsxRuntimeProfileLog.write(lane_id string, idx int, runtime_profile string, ctx &vjsx.Context) {
	snapshot := vjsx.runtime_profile_snapshot(ctx)
	kind := snapshot.infer_kind()
	expected_kind := match runtime_profile {
		'', 'script' { vjsx.RuntimeProfileKind.script }
		'node' { vjsx.RuntimeProfileKind.node }
		else { vjsx.RuntimeProfileKind.unknown }
	}

	missing := if expected_kind == .unknown {
		[]string{}
	} else {
		snapshot.missing_for(expected_kind)
	}
	log.debug('[vhttpd] vjsx runtime profile lane=${lane_id} idx=${idx} configured=${runtime_profile} inferred=${InProcVjsxRuntimeProfileLog.kind_name(kind)} expected=${InProcVjsxRuntimeProfileLog.kind_name(expected_kind)} missing=${missing.join(',')} modules=${ctx.runtime_modules().join(',')}')
}

fn InProcVjsxRuntimeProfileLog.write_diagnostic(diagnostic vjsx.RuntimeSessionDiagnostic) {
	log.warn('[vhttpd] vjsx runtime diagnostic session=${diagnostic.session_id} kind=${diagnostic.kind} generation=${diagnostic.wakeup_generation} at_ms=${diagnostic.at_ms} message=${diagnostic.message}')
}

// C callback trampoline: V static methods passed directly to
// RuntimeSession.set_diagnostic_handler can emit undeclared __static__ symbols
// in generated C, so the callback boundary must stay as a plain function.
fn inproc_vjsx_runtime_session_diagnostic_handler(diagnostic vjsx.RuntimeSessionDiagnostic) {
	InProcVjsxRuntimeProfileLog.write_diagnostic(diagnostic)
}
