module executor

import json2 as json
import net.http
import time
import vjsx

struct VjsxDirectHttpRequest {
	url        string
	method     string
	body       string
	headers    map[string]string
	timeout_ms int
}

struct VjsxDirectHttpResponse {
	ok      bool
	status  int
	body    string
	headers map[string]string
}

fn InProcVjsxHostApi.direct_http_builder(mut state VjsxExecutorState, idx int) vjsx.HostValueBuilder {
	return fn [mut state, idx] (ctx &vjsx.Context) vjsx.Value {
		return ctx.js_function(fn [mut state, idx, ctx] (args []vjsx.Value) vjsx.Value {
			state.request_host(idx, .request_only) or {
				return ctx.js_throw(ctx.js_error(message: 'network_disabled'))
			}
			state.mu.@lock()
			enabled := state.facade.config.enable_network
			state.mu.unlock()
			if !enabled || args.len != 1 {
				return ctx.js_throw(ctx.js_error(message: 'network_disabled'))
			}
			request := json.decode[VjsxDirectHttpRequest](args[0].to_string()) or {
				return ctx.js_throw(ctx.js_error(message: 'invalid_fetch_request'))
			}
			response := vjsx_direct_http(request) or {
				return ctx.js_throw(ctx.js_error(message: err.msg()))
			}
			return ctx.js_string(json.encode(response))
		})
	}
}

fn vjsx_direct_http(request VjsxDirectHttpRequest) !VjsxDirectHttpResponse {
	method := http.Method.from(request.method.to_lower())!
	mut header := http.new_header()
	for name, value in request.headers {
		header.set_custom(name, value)!
	}
	timeout := time.millisecond * i64(request.timeout_ms)
	response := http.fetch(
		url:                  request.url
		method:               method
		header:               header
		data:                 request.body
		allow_redirect:       false
		validate:             true
		max_retries:          1
		read_timeout:         timeout
		write_timeout:        timeout
		stop_copying_limit:   262144
		stop_receiving_limit: 262144
	)!
	mut headers := map[string]string{}
	for name in response.header.unique_keys() {
		headers[name.to_lower()] = response.header.get_custom(name) or { '' }
	}
	return VjsxDirectHttpResponse{
		ok:      true
		status:  response.status_code
		body:    response.body
		headers: headers
	}
}
