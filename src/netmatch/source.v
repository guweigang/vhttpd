module netmatch

import net

struct Address {
mut:
	b     [16]u8
	width int
}

// inet_pton accepts only numeric literals. V slices need not be NUL terminated.
fn address(s string) !Address {
	if s.len == 0 || s.len > 45 || s.contains_any('%\x00') { return error('invalid address') }
	v6 := s.contains(':')
	mut a := Address{ width: if v6 { 128 } else { 32 } }
	family := if v6 { net.AddrFamily.ip6 } else { net.AddrFamily.ip }
	mut buf := [46]u8{}
	for i, c in s {
		if c == 0 { return error('invalid address') }
		buf[i] = c
	}
	if unsafe { C.inet_pton(i32(family), &char(&buf[0]), &a.b[0]) } != 1 {
		return error('invalid address')
	}
	if v6 && a.b[10] == 255 && a.b[11] == 255 && a.b[..10].all(it == 0) {
		for i in 0 .. 4 { a.b[i] = a.b[i + 12] }
		a.width = 32
	}
	return a
}

fn (a Address) text() string {
	if a.width == 32 { return '${a.b[0]}.${a.b[1]}.${a.b[2]}.${a.b[3]}' }
	if a.width == 128 { return net.canonical_ipv6_from_bytes(a.b[..]) or { '' } }
	return ''
}

struct Block {
	base Address
	bits int
}

fn blocks(values []string, trust bool) ![]Block {
	mut out := []Block{}
	for s in values {
		raw, mask := s.split_once('/') or { return error('invalid CIDR: ${s}') }
		a := address(raw)!
		if mask.len !in 1 .. 4 || !mask.bytes().all(it.is_digit()) {
			return error('invalid CIDR: ${s}')
		}
		bits := mask.int() - if raw.contains(':') && a.width == 32 { 96 } else { 0 }
		if bits < 0 || bits > a.width || (trust && bits == 0) {
			return error('invalid CIDR prefix: ${s}')
		}
		out << Block{a, bits}
	}
	return out
}

fn (a Address) inside(ranges []Block) bool {
	for r in ranges {
		if a.width != r.base.width { continue }
		n := r.bits / 8
		mut i := 0
		for i < n && a.b[i] == r.base.b[i] { i++ }
		if i == n && (r.bits % 8 == 0 || (a.b[n] ^ r.base.b[n]) >> (8 - r.bits % 8) == 0) {
			return true
		}
	}
	return false
}

pub struct Trust {
	proxies []Block
	hops    int
	limit   int
}

pub fn trust(mode string, proxies []string, hops int, limit int) !Trust {
	if mode in ['', 'peer'] && proxies.len == 0 { return Trust{} }
	if mode != 'xff' || proxies.len == 0 || hops < 1 || hops > 64 || limit < 1 || limit > 16384 {
		return error('invalid client_address policy')
	}
	return Trust{blocks(proxies, true)!, hops, limit}
}

pub struct Source {
pub:
	ip     string
	reason string
	addr   Address
}

pub fn (t Trust) resolve(peer string, values []string) Source {
	direct := address(peer) or { return Source{ reason: 'invalid_peer' } }
	if !direct.inside(t.proxies) { return Source{direct.text(), 'peer', direct} }
	if values.len != 1 || values[0].len > t.limit { return Source{ reason: 'invalid_xff' } }
	chain := values[0].split(',')
	if chain.len > t.hops { return Source{ reason: 'too_many_hops' } }
	mut selected := Address{}
	for i := chain.len - 1; i >= 0; i-- {
		item := address(chain[i].trim(' \t')) or { return Source{ reason: 'invalid_xff' } }
		if selected.width == 0 && !item.inside(t.proxies) { selected = item }
	}
	if selected.width == 0 { return Source{ reason: 'all_trusted' } }
	return Source{selected.text(), 'xff', selected}
}

pub struct Conditions {
	suffixes  []string
	ranges    []Block
	countries []string
	db        &CountryDB = unsafe { nil }
}

fn hostname(s string) string {
	mut name := s
	if host, port := s.split_once(':') {
		if port.len == 0 || port.len > 5 || !port.bytes().all(it.is_digit()) || port.int() > 65535 {
			return ''
		}
		name = host
	}
	if name.ends_with('.') { name = name[..name.len - 1] }
	name = name.to_lower()
	if !name.is_pure_ascii() || !valid_domain(name) || name.bytes().all(it.is_digit() || it == `.`) {
		return ''
	}
	return name
}

pub fn (c Conditions) geo_digest() string {
	if c.countries.len == 0 || isnil(c.db) { return '' }
	return c.db.digest
}

pub fn conditions(suffixes []string, cidrs []string, countries []string, db &CountryDB) !&Conditions {
	mut names := []string{}
	for s in suffixes {
		name := hostname(s)
		if name == '' || s.contains(':') { return error('invalid host suffix: ${s}') }
		names << name
	}
	for code in countries {
		if code.len != 2 || !code.bytes().all(it >= `A` && it <= `Z`) || isnil(db) {
			return error('invalid country or missing database')
		}
	}
	return &Conditions{names, blocks(cidrs, false)!, countries, db}
}

@[heap]
pub struct Facts {
pub:
	source Source
mut:
	checked bool
	digest  string
	country string
}

// Country routing and cache variation share one lookup per request and snapshot.
pub fn (mut f Facts) source_country(db &CountryDB) string {
	if !f.checked || f.digest != db.digest {
		f.digest = db.digest
		f.checked = true
		f.country = db.lookup(f.source.addr) or { '' }
	}
	return f.country
}

pub enum Outcome {
	matched
	host_suffix
	source_unknown
	source_cidr
	country_unknown
	source_country
}

pub fn (c Conditions) check(host string, mut f Facts) Outcome {
	if c.suffixes.len > 0 {
		name := hostname(host)
		if !c.suffixes.any(domain_suffix(name, it)) { return .host_suffix }
	}
	if f.source.addr.width == 0 && (c.ranges.len > 0 || c.countries.len > 0) {
		return .source_unknown
	}
	if c.ranges.len > 0 && !f.source.addr.inside(c.ranges) { return .source_cidr }
	if c.countries.len > 0 {
		country := f.source_country(c.db)
		if country == '' { return .country_unknown }
		if country !in c.countries { return .source_country }
	}
	return .matched
}
