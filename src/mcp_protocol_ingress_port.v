module main

import veb
import executor
import crypto.sha256

struct McpProtocolIngressPort {}

fn (port McpProtocolIngressPort) try_route_http(mut app App, mut ctx Context, req ProtocolHttpRequest) ?veb.Result {
	if req.normalized_target != '/mcp' {
		return none
	}
	engine := app.engine_runtime_snapshot().primary.logic_executor
	if engine is executor.InProcVjsxExecutor {
		if !engine.mcp_authorized(req.headers) {
			return mcp_json_response(mut app, mut ctx, req.method, req.target, req.request_id,
				req.trace_id, req.start_ms, 401, '{"error":"Unauthorized"}', 'unauthorized', {})
		}
		if engine.facade_snapshot().config.variables.managed_access() {
			// Managed tools use POST only. Do not retain long-lived authenticated
			// streams beyond token revocation.
			if req.method == 'GET' {
				return mcp_json_response(mut app, mut ctx, req.method, req.target, req.request_id,
					req.trace_id, req.start_ms, 405, '{"error":"Streaming disabled"}', '', {})
			}
			if req.method == 'DELETE' {
				id := req.headers['mcp-session-id'] or { '' }
				lookup := app.protocols.mcp.lookup_dispatch(id) or {
					return mcp_json_response(mut app, mut ctx, req.method, req.target, req.request_id,
						req.trace_id, req.start_ms, 404, '{"error":"Unknown session"}', '', {})
				}
				if route := lookup.route {
					if route.credential_hash == sha256.hexhash(req.headers['authorization']) {
						return mcp_handle_delete_http(mut app, mut ctx)
					}
				}
				return mcp_json_response(mut app, mut ctx, req.method, req.target, req.request_id,
					req.trace_id, req.start_ms, 404, '{"error":"Unknown session"}', '', {})
			}
		}
	}
	match req.method {
		'GET' { return mcp_handle_get_http(mut app, mut ctx) }
		'POST' { return mcp_handle_post_http(mut app, mut ctx) }
		'DELETE' { return mcp_handle_delete_http(mut app, mut ctx) }
		else { return none }
	}
}
