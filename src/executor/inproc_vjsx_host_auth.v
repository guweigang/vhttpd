module executor

import app_variables
import json2 as json
import vjsx

fn auth_method(store app_variables.Store, op string) vjsx.HostValueBuilder {
	return fn [store, op] (ctx &vjsx.Context) vjsx.Value {
		return ctx.js_function(fn [ctx, store, op] (args []vjsx.Value) vjsx.Value {
			mut input := map[string]string{}
			if args.len > 0 {
				if args.len != 1 || !args[0].is_object() || args[0].is_array() || args[0].is_function() {
					return ctx.js_throw(ctx.js_error(message: 'invalid_auth_request'))
				}
				fields := json.decode[map[string]json.Any](args[0].json_stringify()) or {
					return ctx.js_throw(ctx.js_error(message: 'invalid_auth_request'))
				}
				for key, value in fields {
					if value !is string {
						return ctx.js_throw(ctx.js_error(message: 'invalid_auth_request'))
					}
					input[key] = value.str()
				}
			}
			token := input['token']
			input.delete('token')
			result := store.auth_call(op, token, input) or {
				return ctx.js_throw(ctx.js_error(message: err.msg()))
			}
			return ctx.json_parse(result)
		})
	}
}

fn auth_group(store app_variables.Store, methods map[string]string) vjsx.HostValueBuilder {
	mut fields := []vjsx.HostObjectField{}
	for name, op in methods {
		fields << vjsx.HostObjectField{ name: name, value: auth_method(store, op) }
	}
	return vjsx.host_object(...fields)
}

fn auth_builder(store app_variables.Store) vjsx.HostValueBuilder {
	return vjsx.host_object(vjsx.HostObjectField{
		name:  'passkey'
		value: auth_group(store, {
			'beginRegistration':    'passkey_enroll'
			'finishRegistration':   'passkey_register'
			'beginAuthentication':  'passkey_begin'
			'finishAuthentication': 'passkey_login'
			'beginVerification':    'passkey_verify_begin'
			'finishVerification':   'passkey_verify_finish'
			'beginRecovery':        'passkey_recover_begin'
			'finishRecovery':       'passkey_recover_finish'
			'list':                 'passkey_list'
			'remove':               'passkey_remove'
		})
	}, vjsx.HostObjectField{
		name:  'device'
		value: auth_group(store, {
			'create':  'identity_pair_create'
			'status':  'identity_pair_status'
			'approve': 'identity_pair_approve'
			'reject':  'identity_pair_reject'
			'cancel':  'identity_pair_cancel'
			'claim':   'identity_pair_claim'
		})
	}, vjsx.HostObjectField{
		name:  'session'
		value: auth_group(store, {
			'current':       'current'
			'list':          'identity_devices'
			'revoke':        'identity_revoke'
			'logout':        'logout'
			'requireRecent': 'recent'
		})
	}, vjsx.HostObjectField{
		name:  'identity'
		value: auth_group(store, {
			'create':   'identity_create'
			'login':    'identity_login'
			'bind':     'identity_bind'
			'verify':   'identity_verify'
			'recovery': 'identity_recovery'
		})
	})
}
