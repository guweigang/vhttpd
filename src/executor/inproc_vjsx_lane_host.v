module executor

import vjsx
import configcache

@[heap]
struct VjsxLaneFastCache {
mut:
	a_id               vjsx.Atom
	a_trace_id         vjsx.Atom
	a_method           vjsx.Atom
	a_path             vjsx.Atom
	a_body             vjsx.Atom
	a_scheme           vjsx.Atom
	a_host             vjsx.Atom
	a_port             vjsx.Atom
	a_protocol_version vjsx.Atom
	a_remote_addr      vjsx.Atom
	a_query            vjsx.Atom
	a_headers          vjsx.Atom
	a_cookies          vjsx.Atom
	a_attributes       vjsx.Atom
	a_server           vjsx.Atom
	a_url              vjsx.Atom
	a_uploaded_files   vjsx.Atom
	a_status           vjsx.Atom
	a_body_base64      vjsx.Atom
	a_content_type     vjsx.Atom
	a_x_request_id     vjsx.Atom
	a_x_trace_id       vjsx.Atom
}

fn VjsxLaneFastCache.new(ctx &vjsx.Context) &VjsxLaneFastCache {
	return &VjsxLaneFastCache{
		a_id:               ctx.new_atom('id')
		a_trace_id:         ctx.new_atom('trace_id')
		a_method:           ctx.new_atom('method')
		a_path:             ctx.new_atom('path')
		a_body:             ctx.new_atom('body')
		a_scheme:           ctx.new_atom('scheme')
		a_host:             ctx.new_atom('host')
		a_port:             ctx.new_atom('port')
		a_protocol_version: ctx.new_atom('protocol_version')
		a_remote_addr:      ctx.new_atom('remote_addr')
		a_query:            ctx.new_atom('query')
		a_headers:          ctx.new_atom('headers')
		a_cookies:          ctx.new_atom('cookies')
		a_attributes:       ctx.new_atom('attributes')
		a_server:           ctx.new_atom('server')
		a_url:              ctx.new_atom('url')
		a_uploaded_files:   ctx.new_atom('uploaded_files')
		a_status:           ctx.new_atom('status')
		a_body_base64:      ctx.new_atom('bodyBase64')
		a_content_type:     ctx.new_atom('content-type')
		a_x_request_id:     ctx.new_atom('x-request-id')
		a_x_trace_id:       ctx.new_atom('x-vhttpd-trace-id')
	}
}

fn (mut c VjsxLaneFastCache) free() {
	c.a_id.free()
	c.a_trace_id.free()
	c.a_method.free()
	c.a_path.free()
	c.a_body.free()
	c.a_scheme.free()
	c.a_host.free()
	c.a_port.free()
	c.a_protocol_version.free()
	c.a_remote_addr.free()
	c.a_query.free()
	c.a_headers.free()
	c.a_cookies.free()
	c.a_attributes.free()
	c.a_server.free()
	c.a_url.free()
	c.a_uploaded_files.free()
	c.a_status.free()
	c.a_body_base64.free()
	c.a_content_type.free()
	c.a_x_request_id.free()
	c.a_x_trace_id.free()
}

struct VjsxLaneHost {
mut:
	promise_timeout_ms int
	initialized       bool
	startup_completed bool
	dirty             bool
	source_signature  string
	is_module_entry   bool
	build_directory   ?&VjsxBuildDirectory
	app_ref           ?EmbeddedHost
	wakeup_owner      ?&VjsxLaneWakeupOwner
	session           ?&vjsx.RuntimeSession
	module_binding    ?&vjsx.ScriptModule
	http_dispatcher   ?vjsx.Value
	request_ctx       InProcVjsxRequestContext
	config_cache      ?&configcache.Cache
	fast_cache        ?&VjsxLaneFastCache
}

fn VjsxLaneHost.empty() VjsxLaneHost {
	return VjsxLaneHost{}
}

fn (mut host VjsxLaneHost) destroy() {
	if mut fc := host.fast_cache { fc.free() }
	host.fast_cache = none
	if mut cache := host.config_cache { cache.close() }
	host.config_cache = none
	if owner := host.wakeup_owner { owner.retire() }
	host.wakeup_owner = none
	if dispatcher := host.http_dispatcher { dispatcher.free() }
	host.http_dispatcher = none
	// Module values depend on the session context: release them first.
	if mut binding := host.module_binding {
		if !binding.is_closed() { binding.close() }
	}
	host.module_binding = none
	if mut session := host.session {
		if !session.is_closed() { session.close() }
	}
	host.session = none
	if mut directory := host.build_directory { directory.release() }
	host.build_directory = none
	host.initialized = false
	host.startup_completed = false
	host.dirty = false
	host.source_signature = ''
	host.is_module_entry = false
	host.app_ref = none
	host.request_ctx = InProcVjsxRequestContext{}
}

// The lane owns both resources. Callers borrow only a live session.
fn (host VjsxLaneHost) session_handle() ?&vjsx.RuntimeSession {
	session := host.session or { return none }
	if session.is_closed() { return none }
	return session
}

fn (host VjsxLaneHost) module_handle() ?&vjsx.ScriptModule {
	binding := host.module_binding or { return none }
	if binding.is_closed() { return none }
	return binding
}

fn (host VjsxLaneHost) context() &vjsx.Context {
	session := host.session_handle() or { panic('inproc_vjsx_executor_session_missing') }
	// Lane ownership serializes entry, but HTTP and WebSocket turns can use
	// different native threads. Refresh QuickJS before any raw Context call.
	runtime := session.runtime()
	runtime.update_stack_top()
	return session.context()
}

fn (host VjsxLaneHost) call_handler(handler vjsx.Value, args ...vjsx.AnyValue) !vjsx.Value {
	session := host.session_handle() or { return error('inproc_vjsx_executor_session_missing') }
	turn := begin_vjsx_execution(session)
	defer { session.clear_deadline() }
	value := session.call(handler, ...args) or { return turn.failure(err) }
	return turn.checked(value)
}

fn (host VjsxLaneHost) call_handler_resolved(handler vjsx.Value, args ...vjsx.AnyValue) !vjsx.Value {
	result := host.call_handler(handler, ...args)!
	defer {
		result.free()
	}
	return host.resolve_value(result)
}

fn (host VjsxLaneHost) call_global(name string, args ...vjsx.AnyValue) !vjsx.Value {
	session := host.session_handle() or { return error('inproc_vjsx_executor_session_missing') }
	turn := begin_vjsx_execution(session)
	defer { session.clear_deadline() }
	value := session.call_global(name, ...args) or { return turn.failure(err) }
	return turn.checked(value)
}

fn (host VjsxLaneHost) call_global_resolved(name string, args ...vjsx.AnyValue) !vjsx.Value {
	result := host.call_global(name, ...args)!
	defer {
		result.free()
	}
	return host.resolve_value(result)
}

fn (host VjsxLaneHost) call_global_entry(kind string, arg vjsx.Value) !vjsx.Value {
	session := host.session_handle() or { return error('inproc_vjsx_executor_session_missing') }
	ctx := host.context()
	global_name := InProcVjsxEntryResolver.global_handler_name(kind)
	if global_name == '' {
		exports_value := ctx.js_global('__vhttpd_module_exports')
		defer {
			exports_value.free()
		}
		if exports_value.is_object() && exports_value.has(kind) {
			handler := exports_value.get(kind)
			defer {
				handler.free()
			}
			if handler.is_function() {
				return session.call(handler, arg)
			}
		}
		return error('inproc_vjsx_executor_missing_${kind}_handler')
	}
	handler := ctx.js_global(global_name)
	defer {
		handler.free()
	}
	if handler.is_undefined() || !handler.is_function() {
		return error('inproc_vjsx_executor_missing_${kind}_handler')
	}
	return session.call(handler, arg)
}

fn (host VjsxLaneHost) call_module_entry(kind string, arg vjsx.Value) !vjsx.Value {
	module_binding := host.module_handle() or { return error('inproc_vjsx_executor_missing_${kind}_handler') }
	aliases := InProcVjsxEntryResolver.module_aliases(kind)
	if module_binding.has_export('default') {
		default_export := module_binding.default_export() or {
			return error('inproc_vjsx_executor_missing_${kind}_handler')
		}
		if InProcVjsxEntryResolver.module_has_default_function(kind) && default_export.is_function() {
			default_export.free()
			return module_binding.call_export('default', arg)
		}
		if default_export.is_object() {
			for alias in aliases {
				if !default_export.has(alias) {
					continue
				}
				method := default_export.get(alias)
				is_callable := method.is_function()
				method.free()
				if is_callable {
					default_export.free()
					return module_binding.call_default_method(alias, arg)
				}
			}
		}
		default_export.free()
	}
	for alias in aliases {
		if !module_binding.has_export(alias) {
			continue
		}
		export_value := module_binding.get_export(alias) or { continue }
		is_callable := export_value.is_function()
		export_value.free()
		if is_callable {
			return module_binding.call_export(alias, arg)
		}
	}
	return error('inproc_vjsx_executor_missing_${kind}_handler')
}

fn (host VjsxLaneHost) call_entry(kind string, arg vjsx.Value) !vjsx.Value {
	session := host.session_handle() or { return error('inproc_vjsx_executor_session_missing') }
	turn := begin_vjsx_execution(session)
	defer { session.clear_deadline() }
	value := host.invoke_entry(kind, arg) or { return turn.failure(err) }
	return turn.checked(value)
}

fn (host VjsxLaneHost) invoke_entry(kind string, arg vjsx.Value) !vjsx.Value {
	if host.is_module_entry && host.module_handle() != none {
		return host.call_module_entry(kind, arg) or {
			if err.msg() != 'inproc_vjsx_executor_missing_${kind}_handler' {
				return err
			}
			return host.call_global_entry(kind, arg)
		}
	}
	return host.call_global_entry(kind, arg)
}

fn (host VjsxLaneHost) call_entry_resolved(kind string, arg vjsx.Value) !vjsx.Value {
	result := host.call_entry(kind, arg)!
	defer {
		result.free()
	}
	return host.resolve_value(result)
}
