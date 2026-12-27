module main

import executor
import time
import veb

// One bounded fixed window per listener application, shared by HTTP and
// protocol adapters. Never key a bucket on untrusted proxy headers or tokens.
struct ManagedRequestLimits {
mut:
	minute i64
	counts map[string]int
}

fn (mut r ManagedRequestLimits) admit(peer string, limit int, now i64) bool {
	if now / 60 != r.minute {
		r.minute = now / 60
		r.counts.clear()
	}
	if limit < 1 || r.counts[peer] >= limit || (r.counts.len >= 32768 && peer !in r.counts) {
		return false
	}
	r.counts[peer]++
	return true
}

fn (mut app App) managed_guard(mut ctx Context, view HttpDispatchView) ?veb.Result {
	engine := view.engines.primary.logic_executor
	if engine is executor.InProcVjsxExecutor {
		store := engine.facade_snapshot().config.variables
		if !store.hosted() || !store.declares('managed_request_limit') { return none }
		peer := http_client_address(&ctx)
		domain := store.policy('managed_public_host')
		authority := (ctx.req.header.get(.host) or { ctx.req.host }).to_lower()
		origin := ctx.req.header.get(.origin) or { '' }
		if view.scheme == 'https' {
			ctx.set_custom_header('Strict-Transport-Security', 'max-age=31536000') or {}
		}
		ctx.set_custom_header('X-Content-Type-Options', 'nosniff') or {}
		ctx.set_header(.cache_control, 'no-store')
		if (view.scheme != 'https' && peer !in ['127.0.0.1', '::1', '::ffff:127.0.0.1'])
			|| (domain != '' && ((view.scheme == 'https' && authority !in [domain, domain + ':443'])
				|| (origin != '' && origin != 'https://' + domain))) {
			ctx.res.set_status(.forbidden)
			return ctx.text('Forbidden')
		}
		now := time.now().unix()
		sensitive := ctx.req.url.all_before('?') == store.policy('managed_sensitive_path')
		app.mu.@lock()
		ok := app.managed_limits.admit(peer, store.policy('managed_request_limit').int(), now)
			&& (!sensitive || app.managed_limits.admit('s:' + peer, store.policy('managed_sensitive_limit').int(), now))
		app.mu.unlock()
		if !ok {
			ctx.res.set_status(.too_many_requests)
			ctx.set_custom_header('Retry-After', (60 - now % 60).str()) or {}
			return ctx.text('Too Many Requests')
		}
	}
	return none
}
