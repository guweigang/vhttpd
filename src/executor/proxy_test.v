module executor

import config
import net.http
import os

fn test_proxy_resolves_from_v2_without_a_worker() ! {
	path := os.join_path(@VMODROOT, 'examples', 'headscale', 'vhttpd.toml')
	plan := config.load_runtime_plan_file(path)!
	resolved := LogicExecutorRuntimePlan.resolve_engine_from_plan(config.VhttpdConfig{}, plan.engines['headscale'])!
	assert resolved.executor.kind() == 'proxy'
	assert resolved.executor.model() == .embedded
	assert resolved.worker_backend_mode == .disabled
	assert !resolved.bootstrap.worker_autostart
	assert resolved.bootstrap.worker_sockets.len == 0
}

fn test_proxy_rejects_invalid_origin_and_unsafe_upgrade() {
	for target in ['', 'file:///tmp/app', 'http://example.org/a', 'http://user@host',
		'https://example.org:70000', 'http://host?q=1'] {
		config.validate_proxy_target(target, []) or { continue }
		assert false, target
	}
	for token in ['', '*', 'a,b', 'abc\r\nX-Extra: 1'] {
		config.validate_proxy_target('http://localhost', [token]) or { continue }
		assert false, token
	}
	config.validate_proxy_target('https://localhost', ['test']) or { return }
	assert false
}

fn test_proxy_upgrade_requires_exact_connection_token_and_single_protocol() ! {
	proxy := new_proxy_executor(config.ExecutorConfig{ proxy_upstream: 'http://localhost:8000', proxy_upgrade: ['DERP'] })!
	mut h := http.new_header()
	h.set(.upgrade, 'derp')
	h.set(.connection, 'x-upgrade')
	assert !proxy.allows_upgrade(h)
	h.set(.connection, 'keep-alive, UPgrade')
	assert proxy.allows_upgrade(h)
	h.add(.upgrade, 'other')
	assert !proxy.allows_upgrade(h)
}

fn test_proxy_rewrites_host_and_discards_spoofed_forwarding_headers() ! {
	proxy := new_proxy_executor(config.ExecutorConfig{ proxy_upstream: 'http://localhost:8000' })!
	mut h := http.new_header()
	h.set(.host, 'public.test')
	h.set(.x_forwarded_for, 'untrusted')
	h.set(.x_forwarded_proto, 'https')
	out := proxy.outbound(HttpLogicDispatchRequest{ path: '/api', req: http.Request{ header: h }, remote_addr: '192.0.2.1' })!
	assert out.header.get(.host)? == 'localhost:8000'
	assert out.header.get(.x_forwarded_host)? == 'public.test'
	assert out.header.get(.x_forwarded_for)? == '192.0.2.1'
	assert out.header.get(.x_forwarded_proto)? == 'https'
	assert h.get(.host)? == 'public.test'
}

fn test_proxy_sse_detects_only_successful_event_stream_responses() ! {
	for raw in ['HTTP/1.1 200 OK\r\nContent-Type: text/event-stream-json\r\n\r\n',
		'HTTP/1.1 403 Forbidden\r\nContent-Type: text/event-stream\r\n\r\n',
		'HTTP/1.1 200 OK\r\nX-Other: text/event-stream\r\n\r\n'] {
		head, _ := proxy_response_head(raw)!
		assert !is_event_stream(head)
	}
	resp, _ := proxy_response_head('HTTP/1.1 200 OK\r\nContent-Type: TEXT/EVENT-STREAM; charset=UTF-8\r\nTransfer-Encoding: chunked\r\nContent-Encoding: gzip\r\nConnection: X-Drop\r\nX-Drop: value\r\nSet-Cookie: a=1\r\nSet-Cookie: b=2\r\n\r\n')!
	assert is_event_stream(resp)
	assert resp.header.get(.content_encoding)? == 'gzip'
	assert !resp.header.contains(.transfer_encoding)
	assert !resp.header.contains_custom('X-Drop')
	assert resp.header.values(.set_cookie) == ['a=1', 'b=2']
}

fn test_proxy_download_stream_selection_and_64bit_lengths() ! {
	for size, stream in {
		'0':          false
		'1048576':    false
		'1048577':    true
		'5368709120': true
	} {
		head, length := proxy_response_head('HTTP/1.1 200 OK\r\nContent-Length: ${size}\r\n\r\n')!
		assert should_stream_response(head, length) == stream
		assert head.header.get(.content_length)? == size
	}
	for raw in ['HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n',
		'HTTP/1.1 200 OK\r\nContent-Length: 5\r\nContent-Disposition: attachment; filename=test\r\n\r\n',
		'HTTP/1.1 206 Partial Content\r\nContent-Length: 2\r\n\r\n'] {
		head, length := proxy_response_head(raw)!
		assert should_stream_response(head, length)
	}
	for code in [204, 205, 304, 416] {
		head, length := proxy_response_head('HTTP/1.1 ${code} Status\r\n\r\n')!
		assert !should_stream_response(head, length)
	}
}

fn test_proxy_rejects_ambiguous_download_framing() {
	for fields in ['Content-Length: -5', 'Content-Length: 2\r\nContent-Length: 3',
		'Transfer-Encoding: chunked\r\nContent-Length: 2', 'Content-Length: 18446744073709551616'] {
		_, _ := proxy_response_head('HTTP/1.1 200 OK\r\n${fields}\r\n\r\n') or { continue }
		assert false, fields
	}
}

struct BudgetTestSink {}

fn (mut sink BudgetTestSink) start_stream(_ http.Response, _ bool) ! {}
fn (mut sink BudgetTestSink) write_stream(_ []u8) ! {}

fn test_proxy_buffer_budget_is_shared_and_returned_after_rejection() ! {
	budget := &ProxyBufferBudget{ limit: 8 }
	mut first := new_budgeted_proxy_response(BudgetTestSink{}, budget)
	mut second := new_budgeted_proxy_response(BudgetTestSink{}, budget)
	a := http.Request{ user_ptr: first }
	b := http.Request{ user_ptr: second }
	proxy_response_body(&a, 'hello'.bytes(), 5, 0, 0)!
	proxy_response_body(&b, 'abc'.bytes(), 3, 0, 0)!
	assert budget.used == 8
	mut rejected := false
	proxy_response_body(&b, 'x'.bytes(), 4, 0, 0) or { rejected = true }
	assert rejected && second.overloaded
	assert second.body.len == 3
	second.release_body()
	second.release_body()
	assert budget.used == 5
	proxy_response_body(&a, '123'.bytes(), 8, 0, 0)!
	first.release_body()
	assert budget.used == 0
}

fn test_proxy_stream_does_not_consume_body_budget() ! {
	budget := &ProxyBufferBudget{ limit: 1 }
	mut reader := new_budgeted_proxy_response(BudgetTestSink{}, budget)
	reader.streaming = true
	req := http.Request{ user_ptr: reader }
	proxy_response_body(&req, 'stream'.bytes(), 6, 0, 0)!
	assert budget.used == 0
	assert reader.body.len == 0
}
