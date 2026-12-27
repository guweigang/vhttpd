module executor

import app_variables
import vjsx
import json2 as json

fn InProcVjsxHostApi.variable_builder(store app_variables.Store) vjsx.HostValueBuilder {
	return fn [store] (ctx &vjsx.Context) vjsx.Value {
		return ctx.js_function(fn [ctx, store] (args []vjsx.Value) vjsx.Value {
			if args.len > 0 {
				if value := store.lookup(args[0].to_string()) { return ctx.js_string(value) }
			}
			return if args.len > 1 { args[1].dup_value() } else { ctx.js_undefined() }
		})
	}
}

fn InProcVjsxHostApi.credentials_builder(store app_variables.Store) vjsx.HostValueBuilder {
	return fn [store] (ctx &vjsx.Context) vjsx.Value {
		return ctx.js_function(fn [ctx, store] (args []vjsx.Value) vjsx.Value {
			if args.len != 1 { return ctx.js_undefined() }
			values := store.credentials(args[0].to_string()) or { return ctx.js_undefined() }
			obj := ctx.js_object()
			for k, v in values { obj.set(k, v) }
			return obj
		})
	}
}

fn InProcVjsxHostApi.access_builder(store app_variables.Store) vjsx.HostValueBuilder {
	return fn [store] (ctx &vjsx.Context) vjsx.Value {
		return ctx.js_function(fn [ctx, store] (args []vjsx.Value) vjsx.Value {
			if args.len != 3 {
				return ctx.js_throw(ctx.js_error(message: 'invalid_access_request'))
			}
			input := json.decode[map[string]string](args[2].to_string()) or { return ctx.js_throw(ctx.js_error(
				message: 'invalid_access_request'
			)) }
			value := store.access(args[0].to_string(), args[1].to_string(), input) or {
				return ctx.js_throw(ctx.js_error(message: err.msg()))
			}
			return ctx.js_string(value)
		})
	}
}
