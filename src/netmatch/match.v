// Network predicates only. Callers retain ordering, defaults and actions.
module netmatch

import net

// HTTP compares the entire authority (including a port and trailing dots).
// Keep Unicode uppercasing for non-ASCII values, as in the original matchers.
pub fn matches_any(patterns []string, value string) bool {
	if patterns.len == 0 { return true }
	// A single unpadded ASCII literal needs neither trimming nor Unicode folding.
	if patterns.len == 1 {
		p := patterns[0]
		if p.len > 0 && p[0].is_alnum() && p[p.len - 1].is_alnum()
			&& p.is_pure_ascii() && value.is_pure_ascii() {
			return equal_ascii(p, value)
		}
	}
	ascii := value.is_pure_ascii()
	mut upper := ''
	for pattern in patterns {
		clean := pattern.trim_space()
		if clean == '*' || clean == value { return true }
		if ascii && clean.is_pure_ascii() {
			if equal_ascii(clean, value) { return true }
		} else {
			if upper == '' { upper = value.to_upper() }
			if clean.to_upper() == upper { return true }
		}
	}
	return false
}

@[inline]
fn upper_ascii(c u8) u8 {
	return if c >= `a` && c <= `z` { c - 32 } else { c }
}

fn equal_ascii(a string, b string) bool {
	if a.len != b.len { return false }
	for i, c in a {
		if c != b[i] && upper_ascii(c) != upper_ascii(b[i]) { return false }
	}
	return true
}

// URL hostname only. Never use this to strip a port from an HTTP authority.
@[inline]
pub fn canonical_host(host string) string {
	return host.to_lower().trim_right('.')
}

// Both arguments are already canonical. Check a label boundary without
// allocating a new "." + suffix string for each rule.
@[inline]
pub fn domain_suffix(host string, suffix string) bool {
	if host.len == suffix.len { return host == suffix }
	offset := host.len - suffix.len
	return offset > 0 && host[offset - 1] == `.` && host.ends_with(suffix)
}

pub fn valid_domain(raw string) bool {
	if raw == '' || raw.len > 253 { return false }
	for label in raw.split('.') {
		if label == '' || label.len > 63 || label.starts_with('-') || label.ends_with('-')
			|| !label.bytes().all(it.is_alnum() || it == `-`) {
			return false
		}
	}
	return true
}

// Keep the existing IPv4 parser and its error semantics. Never resolve names.
pub fn compile_cidr(raw string) !net.IPNet {
	return net.parse_cidr(raw)
}

@[inline]
pub fn matches_cidr(block &net.IPNet, host string) bool {
	mut ip := IPv4Lookup{ host: host }
	return ip.matches(block)
}

// One per decision, including negative results. Domain-only paths never parse.
pub struct IPv4Lookup {
pub:
	host string
mut:
	checked bool
	valid   bool
	addr    u32
}

@[inline]
pub fn (mut ip IPv4Lookup) matches(block &net.IPNet) bool {
	if !ip.checked {
		ip.checked = true
		host := ip.host
		if host.len < 7 || host.len > 15 || !host[0].is_digit() { return false }
		ip.addr = net.parse_ip(host) or { return false }
		ip.valid = true
	}
	return ip.valid && (ip.addr & block.mask) == block.network_
}
