module egress

fn test_order_and_ports() ! {
	rules := compile('DOMAIN,api.example.org,DIRECT\nDOMAIN-SUFFIX,example.org,REJECT\nIP-CIDR,10.0.0.0/8,lan\nDST-PORT,443,jp\nDST-PORT,80,us\nMATCH,REJECT')!
	for url, number in {
		'https://API.example.org./':   1
		'https://example.org':         2
		'http://a.b.example.org:8899': 2
		'http://10.255.1.1':           3
		'https://notexample.org':      4
		'http://test:443/':            4
		'http://elsewhere/':           5
		'https://elsewhere:8080/':     6
	} {
		assert route(rules, url)!.number == number, url
	}
	assert route(compile('DOMAIN-SUFFIX,example.org,REJECT\nDOMAIN,api.example.org,DIRECT')!, 'https://api.example.org')!.outbound == 'REJECT'
	assert route([]Rule{}, 'https://example.org')!.outbound == 'DIRECT'
}

fn test_google() ! {
	rules := compile('DOMAIN,oauth2.googleapis.com,jp-hy2\nDOMAIN,openidconnect.googleapis.com,jp-hy2\nMATCH,DIRECT')!
	for host in ['oauth2', 'openidconnect'] {
		assert route(rules, 'https://' + host + '.googleapis.com/')!.outbound == 'jp-hy2'
	}
	assert route(rules, 'https://api.github.com')!.outbound == 'DIRECT'
}

fn test_reject_invalid() {
	for raw in ['api.example.org=jp', '*.org=direct', 'DOMAIN,,a', 'DOMAIN-SUFFIX,*.org,x',
		'MATCH,DIRECT\nMATCH,REJECT', 'DST-PORT,65536,a', 'DST-PORT,0,a', 'IP-CIDR,1.1.1.1/33,x',
		'DOMAIN,a,x\nDOMAIN,A,y', 'UNKNOWN,x,y', 'MATCH,', 'DOMAIN,a,b,c', 'DOMAIN,a,a\n\nMATCH,REJECT'] {
		if _ := compile(raw) {
			assert false, raw
		}
	}
}

fn test_cache_keys_eviction_and_isolation() ! {
	mut m := new_matcher(compile('DST-PORT,443,edge\nMATCH,REJECT')!)
	assert m.resolve('https://EXAMPLE.org/token?code=private')!.outbound == 'edge'
	assert m.resolve('https://example.org:443/path')!.number == 1
	assert m.hits.keys() == ['example.org:443']
	assert m.resolve('http://example.org/')!.outbound == 'REJECT'
	mut other := new_matcher(compile('MATCH,DIRECT')!)
	assert other.resolve('https://example.org')!.outbound == 'DIRECT'
	for i in 0 .. (max_decisions + 10) {
		assert m.resolve('http://a' + i.str() + '.org')!.outbound == 'REJECT'
		assert m.hits.len <= max_decisions
	}
	assert m.resolve('https://example.org')!.outbound == 'edge'
	if _ := m.resolve('file:///etc/hosts') {
		assert false
	}
}

fn test_ordered_and_cached_decisions_match_original_predicates() ! {
	raw := 'DOMAIN,api.test,one\nDOMAIN-SUFFIX,test,two\nIP-CIDR,192.0.2.0/24,three\nDST-PORT,443,REJECT'
	rules := compile(raw)!
	mut matcher := new_matcher(rules)
	for authority in ['API.TEST.', 'test', 'x.api.test', 'nottest', '192.0.2.255', '192.0.3.1'] {
		for port in [80, 443] {
			host := authority.to_lower().trim_right('.')
			number := if host == 'api.test' {
				1
			} else if host == 'test' || host.ends_with('.test') {
				2
			} else if rules[2].cidr.contains(host) {
				3
			} else if port == 443 {
				4
			} else {
				0
			}
			expected := Decision{
				number:   number
				host:     authority.to_lower()
				outbound: if number == 0 { 'DIRECT' } else { rules[number - 1].outbound }
			}
			url := 'http://${authority}:${port}/'
			assert route(rules, url)! == expected
			assert matcher.resolve(url)! == expected
			assert matcher.resolve(url + 'other')! == expected
		}
	}
}

fn test_cidr_first_match_and_invalid_literal_fallback() ! {
	rules := compile('IP-CIDR,10.0.0.0/8,a\nIP-CIDR,192.0.2.0/24,b\nIP-CIDR,192.0.2.5/32,c\nIP-CIDR,0.0.0.0/0,d\nMATCH,REJECT')!
	for host, expected in {
		'10.0.0.1':        'a'
		'192.0.2.5':       'b'
		'0.0.0.0':         'd'
		'255.255.255.255': 'd'
		'192.00.2.5':      'REJECT'
		'192.0.2.256':     'REJECT'
		'::1':             'REJECT'
		'example.org':     'REJECT'
	} {
		assert decide(rules, host, 443).outbound == expected
	}
}
