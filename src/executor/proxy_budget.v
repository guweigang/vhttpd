module executor

import os
import sync

// Shared by all listeners of one server instance. Account payload bytes
// accumulated by non-streaming responses up to the end of HTTP rendering.
@[heap]
pub struct ProxyBufferBudget {
	limit i64 = 256 * 1024 * 1024
mut:
	mu   sync.Mutex
	used i64
}

pub fn new_proxy_buffer_budget() &ProxyBufferBudget {
	mib := os.getenv('VHTTPD_PROXY_BUFFER_MIB').i64()
	if mib < 1 || mib > 1048576 { return &ProxyBufferBudget{} }
	return &ProxyBufferBudget{ limit: mib * 1024 * 1024 }
}

fn (mut state ProxyResponse) reserve_body(size int) ! {
	mut budget := state.budget or { return }
	budget.mu.@lock()
	defer { budget.mu.unlock() }
	if size > budget.limit - budget.used {
		state.overloaded = true
		return error('proxy_buffer_budget_exhausted')
	}
	budget.used += size
	state.reserved += size
}

pub fn (mut state ProxyResponse) release_body() {
	mut budget := state.budget or { return }
	budget.mu.@lock()
	defer { budget.mu.unlock() }
	budget.used -= state.reserved
	state.reserved = 0
}
