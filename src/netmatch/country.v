module netmatch

import crypto.sha256
import os

// Immutable MaxMind DB v2 snapshot. Only country.iso_code is authoritative.
// https://maxmind.github.io/MaxMind-DB/
@[heap]
pub struct CountryDB {
	data    string
	nodes   int
	stride  int
	base    int
	end     int
	version int
	v4root  int
pub:
	digest string
}

fn number(s string, pos int, n int) !int {
	if pos < 0 || n < 0 || n > 4 || pos > s.len - n { return error('invalid MMDB integer') }
	mut x := 0
	for i in pos .. pos + n { x = int(u32(x) << 8) | int(s[i]) }
	if x < 0 { return error('oversized MMDB integer') }
	return x
}

struct Field {
	kind int
	pos  int
	size int
	next int
}

// Skip embedded containers without chasing their pointers. Follow pointers
// only for requested keys and values, with explicit bounds on nesting.
fn field(s string, base int, offset int, depth int, follow bool) !Field {
	if depth > 32 || offset < base || offset >= s.len { return error('invalid MMDB field') }
	ctrl := int(s[offset])
	mut kind := ctrl >> 5
	mut p := offset + 1
	mut size := ctrl & 31
	if kind == 1 {
		n := 1 + ((ctrl >> 3) & 3)
		low := number(s, p, n)!
		if !follow { return Field{1, p, n, p + n} }
		ptr := if n == 4 { low } else { low + ((ctrl & 7) << (8 * n)) + [0, 0, 2048, 526336][n] }
		if ptr >= s.len - base { return error('invalid MMDB pointer') }
		f := field(s, base, base + ptr, depth + 1, true)!
		return Field{ ...f, next: p + n }
	}
	if kind == 0 {
		kind = 7 + number(s, p, 1)!
		p++
	}
	if size >= 29 {
		n := size - 28
		size = [0, 29, 285, 65821][n] + number(s, p, n)!
		p += n
	}
	mut end := p
	if kind in [7, 11] {
		count := if kind == 7 { size * 2 } else { size }
		for _ in 0 .. count {
			child := field(s, base, end, depth + 1, false)!
			end = child.next
		}
	} else if kind != 14 {
		if size > s.len - p { return error('truncated MMDB field') }
		end += size
	}
	return Field{kind, p, size, end}
}

fn (f Field) get(s string, base int, key string) !Field {
	if f.kind != 7 { return error('expected MMDB map') }
	mut p := f.pos
	for _ in 0 .. f.size {
		k := field(s, base, p, 0, true)!
		if k.kind != 2 { return error('invalid MMDB key') }
		found := k.size == key.len && s[k.pos..k.pos + k.size] == key
		v := field(s, base, k.next, 0, found)!
		if found { return v }
		p = v.next
	}
	return error('MMDB key missing: ${key}')
}

fn (f Field) integer(s string, key string) !int {
	item := f.get(s, 0, key)!
	if item.kind !in [5, 6] { return error('invalid MMDB metadata') }
	return number(s, item.pos, item.size)
}

fn (f Field) text(s string) !string {
	if f.kind != 2 { return error('invalid MMDB string') }
	return s[f.pos..f.pos + f.size]
}

pub fn load_country(path string, digest string) !&CountryDB {
	if digest.len != 64 || path == '' || os.file_size(path) > 536870912 {
		return error('invalid GeoIP configuration')
	}
	raw := os.read_file(path)!
	if sha256.hexhash(raw) != digest.to_lower() { return error('GeoIP SHA256 mismatch') }
	marker := '\xab\xcd\xefMaxMind.com'
	end := raw.last_index(marker) or { return error('missing MMDB metadata') }
	meta := raw[end + marker.len..]
	if meta.len > 131072 { return error('oversized MMDB metadata') }
	root := field(meta, 0, 0, 0, true)!
	kind := root.get(meta, 0, 'database_type')!
	nodes := root.integer(meta, 'node_count')!
	width := root.integer(meta, 'record_size')!
	version := root.integer(meta, 'ip_version')!
	if root.integer(meta, 'binary_format_major_version')! != 2 || !kind.text(meta)!.ends_with('-Country') || width !in [
		24,
		28,
		32,
	] || version !in [4, 6] || nodes <= 0 || nodes > (end - 16) / (width / 4) {
		return error('unsupported Country MMDB')
	}
	base := nodes * (width / 4) + 16
	for i in base - 16 .. base { if raw[i] != 0 { return error('invalid MMDB separator') } }
	mut db := &CountryDB{ data: raw[..end], nodes: nodes, stride: width / 4, base: base, end: end, version: version, digest: digest }
	// Reject out-of-section tree pointers before exposing a new snapshot.
	for i in 0 .. nodes {
		for bit in 0 .. 2 {
			child := db.child(i, bit)!
			if child > nodes && (child - nodes < 16 || child - nodes - 16 >= end - base) {
				return error('invalid MMDB tree pointer')
			}
		}
	}
	mut v4 := 0
	if version == 6 {
		for _ in 0 .. 96 {
			if v4 >= nodes { break }
			v4 = db.child(v4, 0)!
		}
	}
	return &CountryDB{ ...db, v4root: v4 }
}

fn (db CountryDB) child(index int, bit int) !int {
	p := index * db.stride
	if db.stride == 7 {
		mid := int(db.data[p + 3])
		hi := if bit == 0 { mid >> 4 } else { mid & 15 }
		return (hi << 24) | number(db.data, p + bit * 4, 3)!
	}
	return number(db.data, p + bit * (db.stride / 2), db.stride / 2)
}

// Restrict IPv6 to global unicast, excluding special assignments,
// documentation prefixes and 6to4. Never infer geography from a tunnel.
fn (a Address) public_ip() bool {
	b := a.b
	if a.width == 128 {
		if b[0] & 0xe0 != 0x20 { return false }
		if b[0] == 0x20 && b[1] == 1 {
			return b[2] >= 2 && !(b[2] == 0x0d && b[3] == 0xb8)
		}
		return !(b[0] == 0x20 && b[1] == 2) && !(b[0] == 0x3f && b[1] & 0xf0 == 0xf0)
	}
	if a.width != 32 || b[0] >= 224 { return false }
	return match b[0] {
		0, 10, 127 { false }
		100 { b[1] & 0xc0 != 64 }
		169 { b[1] != 254 }
		172 { b[1] & 0xf0 != 16 }
		192 { b[1] != 168 && !(b[1] == 0 && b[2] in [0, 2]) && !(b[1] == 88 && b[2] == 99) }
		198 { b[1] !in [18, 19] && !(b[1] == 51 && b[2] == 100) }
		203 { b[1] != 0 || b[2] != 113 }
		else { true }
	}
}

fn (db CountryDB) lookup(a Address) !string {
	if !a.public_ip() || (a.width == 128 && db.version == 4) { return '' }
	mut x := if a.width == 32 { db.v4root } else { 0 }
	for i in 0 .. a.width {
		if x >= db.nodes { break }
		x = db.child(x, int((a.b[i / 8] >> (7 - i % 8)) & 1))!
	}
	if x == db.nodes { return '' }
	if x < db.nodes + 16 || x - db.nodes - 16 >= db.end - db.base {
		return error('invalid MMDB record')
	}
	record := field(db.data, db.base, db.base + (x - db.nodes - 16), 0, true)!
	country := record.get(db.data, db.base, 'country')!
	code := country.get(db.data, db.base, 'iso_code')!
	return code.text(db.data)
}
