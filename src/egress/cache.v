module egress

import sync

// One cache per policy snapshot. Never store request paths, proxy URLs,
// credentials or the short-lived local CONNECT capability.
@[heap]
pub struct Matcher {
	rules []Rule
mut:
	mu   sync.Mutex
	hits map[string]Decision
}

const max_decisions = 256

pub fn new_matcher(rules []Rule) &Matcher {
	return &Matcher{ rules: rules.clone() }
}

pub fn (mut m Matcher) resolve(url string) !Decision {
	host, port := destination(url)!
	if host.len > 254 { return error('network_invalid_target') }
	key := host + ':' + port.str()
	m.mu.@lock()
	defer { m.mu.unlock() }
	if decision := m.hits[key] { return decision }
	d := decide(m.rules, host, port)
	result := Decision{ ...d, host: host }
	if m.hits.len >= max_decisions { m.hits.clear() }
	m.hits[key] = result
	return result
}
