module executor

import sync
import vjsx

struct McpWait {
	key     string
	version string
	ms      int
}

// Invalidation hints only. Applications retain durable data and cursors.
@[heap]
pub struct McpSignals {
mut:
	mu       sync.Mutex
	serial   u64
	versions map[string]u64
	waiters  int
}

pub fn (mut s McpSignals) version(key string, publish bool) string {
	s.mu.@lock()
	defer { s.mu.unlock() }
	if publish {
		if s.versions.len >= 8192 && key !in s.versions {
			// Eviction invalidates existing watches for this key.
			s.versions.delete(s.versions.keys()[0])
		}
		s.serial++
		s.versions[key] = s.serial
	}
	return s.versions[key].str()
}

fn (mut s McpSignals) reserve() bool {
	s.mu.@lock()
	defer { s.mu.unlock() }
	if s.waiters >= 64 { return false }
	s.waiters++
	return true
}

fn (mut s McpSignals) release_slot() {
	s.mu.@lock()
	s.waiters--
	s.mu.unlock()
}

fn (mut s McpSignals) builder() vjsx.HostValueBuilder {
	return fn [mut s] (ctx &vjsx.Context) vjsx.Value {
		return ctx.js_function(fn [ctx, mut s] (args []vjsx.Value) vjsx.Value {
			if args.len != 2 { return ctx.js_string('') }
			key := args[1].to_string()
			if key.len == 0 || key.len > 512 {
				return ctx.js_throw(ctx.js_error(message: 'Invalid resource key'))
			}
			return ctx.js_string(s.version(key, args[0].to_string() == 'publish'))
		})
	}
}
