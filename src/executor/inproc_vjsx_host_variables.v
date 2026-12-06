module executor

import app_variables
import vjsx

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
