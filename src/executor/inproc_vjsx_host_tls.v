module executor

import vjsx

pub struct TlsManagementRequest {
pub:
	listener     string
	host         string
	list_targets    bool
	check_readiness bool
}

pub struct TlsManagedTarget {
pub:
	cert  string
	key   string
	hosts []string
}

pub fn (e InProcVjsxExecutor) set_tls_management(manage fn (TlsManagementRequest) !string) {
	mut state := e.state
	state.mu.@lock()
	state.tls_manage = manage
	state.mu.unlock()
}

pub fn (e InProcVjsxExecutor) engine_id() string {
	mut state := e.state
	state.mu.@lock()
	defer { state.mu.unlock() }
	return state.application_log_scope.engine_id
}

fn InProcVjsxHostApi.tls_activate_builder(mut state VjsxExecutorState, idx int) vjsx.HostValueBuilder {
	return fn [mut state, idx] (ctx &vjsx.Context) vjsx.Value {
		return ctx.js_function(fn [mut state, idx, ctx] (args []vjsx.Value) vjsx.Value {
			if args.len < 1 || args.len > 4 || !args[0].is_string() {
				return ctx.js_throw(ctx.js_error(message: 'listener ID required'))
			}
			state.request_host(idx, .request_only) or {
				return ctx.js_throw(ctx.js_error(message: 'tls_activation_forbidden'))
			}
			state.mu.@lock()
			manage := state.tls_manage
			state.mu.unlock()
			if call := manage {
				response := call(TlsManagementRequest{
					listener:     args[0].to_string()
					host:         if args.len > 1 { args[1].to_string() } else { '' }
					list_targets:    args.len == 3 && args[2].to_bool()
					check_readiness: args.len == 4
				}) or {
					return ctx.js_throw(ctx.js_error(message: err.msg()))
				}
				return ctx.js_string(response)
			}
			return ctx.js_throw(ctx.js_error(message: 'tls_activation_forbidden'))
		})
	}
}
