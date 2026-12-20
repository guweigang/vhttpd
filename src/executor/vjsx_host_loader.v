module executor

import os
import json2
import vjsx
import vjsx.runtimejs

const vhttpd_vjsx_asset_env = 'VJSX_ASSET_ROOT'

struct VjsxHostLoader {}

struct VjsxHostPath {}

pub fn VjsxHostLoader.asset_root() string {
	return os.getenv(vhttpd_vjsx_asset_env).trim_space()
}

fn VjsxHostLoader.entry_runs_as_module(app_entry string) !bool {
	if vjsx.is_typescript_file(app_entry) {
		return true
	}
	if app_entry.ends_with('.mjs') || app_entry.ends_with('.cjs') || app_entry.ends_with('.mts')
		|| app_entry.ends_with('.cts') {
		return true
	}
	if app_entry.ends_with('.js') {
		return false
	}
	return error('inproc_vjsx_executor_unsupported_entry:${app_entry}')
}

fn (config VjsxRuntimeFacadeConfig) fs_roots() []string {
	mut roots := []string{}
	if config.module_root.trim_space() != '' {
		roots << config.module_root
	}
	if config.app_entry.trim_space() != '' {
		roots << os.dir(config.app_entry)
	}
	roots << os.getwd()
	return roots.filter(it.trim_space() != '')
}

fn VjsxHostPath.relative(from string, to string) string {
	from_abs := os.abs_path(from)
	to_abs := os.abs_path(to)
	sep := os.path_separator.str()
	from_parts := from_abs.split(sep).filter(it.len > 0)
	to_parts := to_abs.split(sep).filter(it.len > 0)
	mut common := 0
	for common < from_parts.len && common < to_parts.len && from_parts[common] == to_parts[common] {
		common++
	}
	mut parts := []string{}
	for _ in common .. from_parts.len {
		parts << '..'
	}
	for part in to_parts[common..] {
		parts << part
	}
	if parts.len == 0 {
		return '.'
	}
	return parts.join(sep)
}

fn VjsxHostPath.import_specifier(from_path string, to_path string) string {
	mut rel := VjsxHostPath.relative(os.dir(from_path), to_path)
	if !rel.starts_with('.') {
		rel = './' + rel
	}
	return rel.replace('\\', '/')
}

fn VjsxHostLoader.default_build_root() string {
	return os.join_path(os.temp_dir(), $if windows { 'vh' } $else { 'vhttpd_vjsx' })
}

fn (config VjsxRuntimeFacadeConfig) build_root_path() string {
	if config.build_root.trim_space() != '' {
		return os.abs_path(config.build_root)
	}
	return VjsxHostLoader.default_build_root()
}

// Naming prefix only. A path is owned only after exclusive directory reservation.
pub fn (config VjsxRuntimeFacadeConfig) lane_temp_root(idx int, source_signature string) string {
	entry_abs := os.abs_path(config.app_entry)
	entry_name := os.base(entry_abs).trim_space().replace(' ', '_')
	cache_root := config.build_root_path()
	$if windows { return os.join_path(cache_root, 'b${idx}') }
	return os.join_path(cache_root,
		'${entry_name}.${source_signature}.pid_${os.getpid()}.lane_${idx}.vjsxbuild')
}

// Script entries keep global completion semantics; CommonJS mirrors live with
// the lane so deferred imports remain available after bootstrap.
fn (host VjsxLaneHost) load_prepared_script(config VjsxRuntimeFacadeConfig, prepared_entry string) !vjsx.Value {
	ctx := host.context()
	if prepared_entry != '' {
		host.eval_module_bounded(os.read_file(prepared_entry)!, prepared_entry, true)!
		return ctx.js_undefined()
	}
	value := ctx.eval_file(os.real_path(config.app_entry), vjsx.type_global)!
	defer { value.free() }
	return host.resolve_value(value)
}

// Evaluate before crossing the synchronous SDK bridge. Only the managed
// module handle escapes, and the temporary global is always removed.
fn (host VjsxLaneHost) import_prepared_entry(entry string) !vjsx.ScriptModule {
	mut session := host.session_handle() or { return error('inproc_vjsx_executor_session_missing') }
	ctx := session.context()
	wrapper := os.join_path(os.dir(entry), '__vhttpd_lane_loader__.mjs')
	specifier := VjsxHostPath.import_specifier(wrapper, entry)
	global := ctx.js_global()
	defer {
		global.delete('__vhttpd_lane_exports')
		global.free()
	}
	encoded := json2.encode(specifier, escape_unicode: true, time_as_unix: true)
	host.eval_module_bounded('import * as __vhttpd_lane_exports from ${encoded}; globalThis.__vhttpd_lane_exports = __vhttpd_lane_exports;', wrapper, false)!
	session.set_runtime_bridge(vjsx.RuntimeSessionBridge{
		run:         runtimejs.run_runtime_entry
		load_module: vjsx_host_load_prepared_module
	})
	defer { session.set_runtime_bridge(runtimejs.runtime_session_bridge()) }
	return session.import_module(entry)
}

// Callback stays a plain function for V's generated C function-pointer ABI.
fn vjsx_host_load_prepared_module(ctx &vjsx.Context, entry string, _temp_root string) !vjsx.Value {
	exports := ctx.js_global('__vhttpd_lane_exports')
	if exports.is_undefined() || exports.is_null() {
		exports.free()
		return error('inproc_vjsx_executor_module_namespace_missing:${entry}')
	}
	return exports
}
