module netmatch

import os
import crypto.sha256

fn test_official_country_fixture() ! {
	path := os.getenv('VHTTPD_TEST_MMDB')
	if path == '' { return }
	db := load_country(path, sha256.hexhash(os.read_file(path)!))!
	assert db.lookup(address('81.2.69.142')!)! == 'GB'
	assert db.lookup(address('2001:218::')!)! == 'JP'
	assert db.lookup(address('127.0.0.1')!)! == ''
}

fn test_source_chain() ! {
	t := trust('xff', ['10.0.0.0/8', '2001:db8::/48'], 3, 64)!
	assert t.resolve('10.0.0.1', ['1.2.3.4, ::ffff:192.0.2.5,2001:db8::1']).ip == '192.0.2.5'
	assert t.resolve('8.8.8.8', ['1.1.1.1']).ip == '8.8.8.8'
	for chain in [['1.1.1.1', '8.8.8.8'], ['10.0.0.1'], ['1.2.3.4:80'], ['fe80::1%lo'],
		['bad,8.8.8.8'], ['::1,::2,::3,::4'], [' '.repeat(65)], []string{}] {
		assert t.resolve('10.0.0.1', chain).ip == ''
	}
	if _ := trust('xff', ['::/0'], 2, 128) {
		assert false
	}
	c := conditions(['Vman.Pub'], ['2001:db8::/49', '192.0.2.0/25'], [], unsafe { nil })!
	mut f := Facts{ source: Trust{}.resolve('2001:db8::1', []) }
	assert c.check('a.vman.pub.:443', mut f) == .matched
	assert c.check('evilvman.pub', mut f) == .host_suffix
	f = Facts{ source: Trust{}.resolve('192.0.2.128', []) }
	assert c.check('vman.pub', mut f) == .source_cidr
}

// Single IPv4 node, left points to a map, right has no record. No licensed data.
fn test_synthetic_mmdb_and_bounds() ! {
	path := os.join_path(os.temp_dir(), 'gateway-${os.getpid()}.mmdb')
	defer { os.rm(path) or {} }
	meta := '\xab\xcd\xefMaxMind.com\xe5Mdatabase_typeLTest-CountryJnode_count\xc1\x01Krecord_size\xa1\x18Jip_version\xa1\x04[binary_format_major_version\xa1\x02'
	tree := '\x00\x00\x11\x00\x00\x01' + '\x00'.repeat(16)
	body := '\xe1Gcountry\xe1Hiso_codeBJP'
	raw := tree + body + meta
	os.write_file(path, raw)!
	db := load_country(path, sha256.hexhash(raw))!
	assert db.lookup(address('8.8.8.8')!)! == 'JP'
	assert db.lookup(address('128.8.8.8')!)! == ''
	assert db.lookup(address('10.0.0.1')!)! == ''
	for broken in [raw[..10], tree + meta, raw.replace('Test-Country', 'Test-Unknown')] {
		os.write_file(path, broken)!
		if _ := load_country(path, sha256.hexhash(broken)) {
			assert false
		}
	}
	if _ := field('\x20\x00', 0, 0, 0, true) {
		assert false
	}
}
