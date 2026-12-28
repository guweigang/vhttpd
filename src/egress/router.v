module egress

import net
import net.urllib

pub struct Rule {
pub:
	kind     string
	value    string
	outbound string
	cidr     net.IPNet
}

pub struct Decision {
pub:
	outbound string = 'DIRECT'
	number   int
	host     string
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

fn port_number(raw string) !int {
	p := raw.int()
	if p !in 1 .. 65536 || p.str() != raw { return error('network_invalid_rules') }
	return p
}

pub fn (r Rule) line() string {
	return r.kind + ',' + if r.kind == 'MATCH' { r.outbound } else { r.value + ',' + r.outbound }
}

pub fn compile(raw string) ![]Rule {
	if raw == '' { return []Rule{} }
	if raw.len > 16384 { return error('network_invalid_rules') }
	lines := raw.trim_space().split_into_lines()
	if raw.trim_space() == '' || lines.len == 0 { return error('network_invalid_rules') }
	mut rules := []Rule{}
	mut seen := map[string]bool{}
	for i, line in lines {
		fields := line.split(',').map(it.trim_space())
		kind := fields[0].to_upper()
		if (kind == 'MATCH' && (i != lines.len - 1 || fields.len != 2)) || (kind != 'MATCH' && fields.len != 3) {
			return error('network_invalid_rules')
		}
		id := fields.last()
		if id !in ['DIRECT', 'REJECT'] && (id == '' || id.len > 64 || id != id.to_lower() || !id[0].is_alnum() || id == 'direct' || !id.bytes().all(it.is_alnum() || it == `-` || it == `_`)) {
			return error('network_invalid_rules')
		}
		value := if kind == 'MATCH' { '' } else { fields[1].to_lower() }
		mut block := net.IPNet{}
		match kind {
			'DOMAIN', 'DOMAIN-SUFFIX' {
				if !valid_domain(value) { return error('network_invalid_rules') }
			}
			'DST-PORT' { port_number(value)! }
			'IP-CIDR' { block = net.parse_cidr(value) or { return error('network_invalid_rules') } }
			'MATCH' {}
			else { return error('network_invalid_rules') }
		}
		key := kind + ',' + value
		if key in seen { return error('network_invalid_rules') }
		seen[key] = true
		rules << Rule{ kind: kind, value: value, outbound: id, cidr: block }
	}
	if rules.map(it.line()).join('\n').len > 16384 { return error('network_invalid_rules') }
	return rules
}

pub fn decide(rules []Rule, hostname string, port int) Decision {
	host := hostname.to_lower().trim_right('.')
	for i, r in rules {
		hit := match r.kind {
			'DOMAIN' { host == r.value }
			'DOMAIN-SUFFIX' { host == r.value || host.ends_with('.' + r.value) }
			'IP-CIDR' { r.cidr.contains(host) }
			'DST-PORT' { port == r.value.int() }
			'MATCH' { true }
			else { false }
		}
		if hit { return Decision{ outbound: r.outbound, number: i + 1, host: host } }
	}
	return Decision{ host: host }
}

fn destination(url string) !(string, int) {
	target := urllib.parse(url) or { return error('network_invalid_target') }
	host := target.hostname()
	if host.trim_right('.') == '' || target.scheme !in ['https', 'http'] {
		return error('network_invalid_target')
	}
	port := if target.port() != '' {
		port_number(target.port()) or { return error('network_invalid_target') }
	} else if target.scheme == 'https' {
		443
	} else {
		80
	}
	return host.to_lower(), port
}

pub fn route(rules []Rule, url string) !Decision {
	host, port := destination(url)!
	d := decide(rules, host, port)
	return Decision{ ...d, host: host }
}
