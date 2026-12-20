module executor

import config
import net.http
import time
import upstream.transport

pub struct ProxyExecutor {
	DisabledLogicExecutor
	handler         &http.ReverseProxy @[required]
	protocols       []string
	read_timeout_ms int
}

pub fn new_proxy_executor(cfg config.ExecutorConfig) !ProxyExecutor {
	config.validate_proxy_target(cfg.proxy_upstream, cfg.proxy_upgrade)!
	mut handler := http.new_single_host_reverse_proxy(cfg.proxy_upstream)!
	handler.config.preserve_host = cfg.proxy_preserve_host
	return ProxyExecutor{ handler: handler, read_timeout_ms: cfg.proxy_read_timeout_ms, protocols: cfg.proxy_upgrade.map(it.to_lower()) }
}

pub fn (e ProxyExecutor) kind() string { return 'proxy' }

pub fn (e ProxyExecutor) provider() string { return 'proxy' }

pub fn (e ProxyExecutor) model() LogicExecutorModel { return .embedded }

pub fn (e ProxyExecutor) admin_details() LogicExecutorAdminDetails {
	return LogicExecutorAdminDetails{ kind: e.kind(), provider: e.provider(), model: e.model().str() }
}

fn strip_connection_headers(mut h http.Header) {
	for token in h.values(.connection).join(',').split(',') {
		h.delete_custom(token.trim_space())
	}
	for key in ['Connection', 'Keep-Alive', 'Proxy-Connection', 'Proxy-Authenticate',
		'Proxy-Authorization', 'TE', 'Trailer', 'Transfer-Encoding', 'Upgrade', 'Content-Length',
		'Expect'] {
		h.delete_custom(key)
	}
}

fn (e ProxyExecutor) outbound(req HttpLogicDispatchRequest) !http.Request {
	if !req.path.starts_with('/') || req.path.starts_with('//') || req.path.contains_any(' \r\n\t#') {
		return error('invalid proxy target')
	}
	mut h := req.req.header
	host := h.get(.host) or { req.req.host }
	scheme := h.get(.x_forwarded_proto) or { 'http' }
	strip_connection_headers(mut h)
	for key in h.unique_keys() {
		if key.to_lower().starts_with('x-forwarded-') || key.to_lower() in ['forwarded', 'x-real-ip'] {
			h.delete_custom(key)
		}
	}
	h.set(.host, if e.handler.config.preserve_host { host } else { e.handler.config.target.host })
	h.set(.x_forwarded_host, host)
	h.set(.x_forwarded_proto, scheme)
	if req.remote_addr != '' { h.set(.x_forwarded_for, req.remote_addr) }
	return http.Request{ method: req.req.method, header: h, host: host, url: req.path, data: req.req.data, max_retries: 1, on_progress: check_proxy_size }
}

// The V stop_receiving_limit option returns a partial response. Fail closed instead.
fn check_proxy_size(_ &http.Request, _ []u8, received u64) ! {
	if received > 64 * 1024 * 1024 { return error('proxy response exceeds 64 MiB') }
}

pub fn (e ProxyExecutor) dispatch_http(mut app AppFacade, req HttpLogicDispatchRequest) !HttpLogicDispatchOutcome {
	mut out := e.outbound(req)!
	$if vhttpd_upload ? {
		if req.req.stream_body {
			out.upload = req.req.upload
			out.upload_length = req.req.upload_length
			out.disable_connection_reuse = true
		}
	}
	if e.read_timeout_ms > 0 { out.read_timeout = i64(e.read_timeout_ms) * time.millisecond }
	if reader := req.proxy_response {
		out.user_ptr = reader
		out.on_progress = proxy_response_progress
		out.on_progress_body = proxy_response_body
		// The callback buffers small bodies and forwards downloads and SSE directly.
		out.stop_copying_limit = 1
	}
	mut resp := e.handler.proxy(mut out) or {
		if reader := req.proxy_response {
			if reader.overloaded {
				return HttpLogicDispatchOutcome{ response: transport.WorkerResponse{ status: 503, body: 'Proxy buffer capacity exhausted', headers: { 'cache-control': 'no-store' } } }
			}
		}
		$if vhttpd_upload ? {
			if req.req.stream_body && err.code() in [400, 413] {
				return HttpLogicDispatchOutcome{ response: transport.WorkerResponse{ status: err.code(), body: err.msg() } }
			}
		}
		return HttpLogicDispatchOutcome{ response: transport.WorkerResponse{ status: 502, body: 'Bad Gateway' } }
	}
	if resp.status_code < 200 {
		return HttpLogicDispatchOutcome{ response: transport.WorkerResponse{ status: 502, body: 'Bad Gateway' } }
	}
	if mut reader := req.proxy_response {
		resp.body = reader.body.str()
	}
	mut headers := map[string]string{}
	for key in resp.header.unique_keys() {
		name := key.to_lower()
		headers[name] = resp.header.custom_values(key).join(if name == 'set-cookie' {
			'\n'
		} else {
			', '
		})
	}
	return HttpLogicDispatchOutcome{ response: transport.WorkerResponse{ status: resp.status_code, headers: headers, body: resp.body } }
}
