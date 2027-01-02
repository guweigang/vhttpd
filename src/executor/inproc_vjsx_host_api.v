module executor

import vjsx
import configcache

struct InProcVjsxHostApi {}

fn InProcVjsxHostApi.install_http_facade(mut ctx vjsx.Context) ! {
	facade_source := inproc_vjsx_http_facade_source.to_string()
	eval_res := ctx.eval(facade_source) or {
		eprintln('[vhttpd] ERROR: js_bootstrap eval failed: ${err.msg()}')
		return err
	}
	defer { eval_res.free() }

	ctx.end()
}

fn InProcVjsxHostApi.builder(mut state VjsxExecutorState, idx int, mut cache configcache.Cache, mut session vjsx.RuntimeSession) vjsx.HostValueBuilder {
	return vjsx.host_object(vjsx.HostObjectField{
		name: 'commands'
		value: InProcVjsxHostApi.commands_builder(mut state, idx)
	}, vjsx.HostObjectField{
		name: 'log'
		value: InProcVjsxHostApi.log_builder(mut state, idx)
	}, vjsx.HostObjectField{
		name: 'applicationInfo'
        value:InProcVjsxHostApi.application_info_builder(mut state)
    }, vjsx.HostObjectField{
        name: 'takeover'
		value: InProcVjsxHostApi.takeover_builder(mut state, idx)
	}, vjsx.HostObjectField{
		name:  'database'
		value: InProcVjsxHostApi.database_builder(mut state, idx)
	}, vjsx.HostObjectField{
		name:  'issueFeishuStream'
		value: InProcVjsxHostApi.feishu_creation_builder(mut state, idx)
	}, vjsx.HostObjectField{
		name:  'tlsActivate'
		value: InProcVjsxHostApi.tls_activate_builder(mut state, idx)
	}, vjsx.HostObjectField{
		name:  'emit'
		value: InProcVjsxHostApi.emit_builder(mut state, idx)
	}, vjsx.HostObjectField{
		name:  'snapshot'
		value: InProcVjsxHostApi.snapshot_builder(state, idx)
	}, vjsx.HostObjectField{
		name:  'sessionStore'
		value: InProcVjsxHostApi.session_store_builder(mut state, idx)
	}, vjsx.HostObjectField{
		name: 'jobCommit'
		value: InProcVjsxHostApi.job_commit_builder(mut state, idx)
	}, vjsx.HostObjectField{
		name: 'mcpEvent'
		value: state.mcp_signals.builder()
	}, vjsx.HostObjectField{
		name:  'auth'
		value: auth_builder(state.facade.config.variables)
	}, vjsx.HostObjectField{
		name: 'managedAccess'
		value: InProcVjsxHostApi.access_builder(state.facade.config.variables)
	}, vjsx.HostObjectField{
		name: 'credentials'
		value: InProcVjsxHostApi.credentials_builder(state.facade.config.variables)
	}, vjsx.HostObjectField{
		name:  'getVar'
		value: InProcVjsxHostApi.variable_builder(state.facade.config.variables)
	}, vjsx.HostObjectField{
		name:  'mail'
		value: InProcVjsxHostApi.mail_builder(mut state, mut session)
	}, vjsx.HostObjectField{
		name:  'config'
		value: InProcVjsxHostApi.config_builder(mut state, idx, mut cache)
	}, vjsx.HostObjectField{
		name:  'readTextFile'
		value: InProcVjsxHostApi.read_text_file_builder(mut state, idx)
	}, vjsx.HostObjectField{
		name:  'findCodexSessionPath'
		value: InProcVjsxHostApi.find_codex_session_builder(mut state, idx)
	}, vjsx.HostObjectField{
		name:  'httpFetch'
		value: InProcVjsxHostApi.http_fetch_builder(mut state, idx)
	}, vjsx.HostObjectField{
		name: 'directHttp'
		value: InProcVjsxHostApi.direct_http_builder(mut state, idx)
	}, vjsx.HostObjectField{
		name:  'bridgeDispatch'
		value: InProcVjsxHostApi.bridge_dispatch_builder(mut state, idx)
	}, vjsx.HostObjectField{
		name:  'websocketDispatch'
		value: InProcVjsxHostApi.websocket_dispatch_builder(mut state, idx)
	})
}

fn InProcVjsxHostApi.install(mut session vjsx.RuntimeSession, mut state VjsxExecutorState, idx int) &configcache.Cache {
	mut ctx := session.context()
	mut cache := &configcache.Cache{}
	InProcVjsxHostApi.install_application_console(ctx, mut state, idx)
	ctx.install_host_api(vjsx.HostApiConfig{
		globals: [
			vjsx.HostGlobalBinding{
				name:  'vhttpdHost'
				value: InProcVjsxHostApi.builder(mut state, idx, mut cache, mut session)
			},
		]
	})
	return cache
}
