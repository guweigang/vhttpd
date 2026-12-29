module netmatch

fn test_http_comparison_preserves_case_folding_and_literal_authority() {
	values := ['', '*', 'A.B', 'a.b', 'a.b.', 'a.b:443', '[::1]', '[::1]:443', '*.b', ' a.b ',
		'É', 'é', 'ı', 'I', 'x-y', 'x_y', '中文']
	for value in values {
		assert matches_any([], value)
		for pattern in values {
			old := pattern.trim_space()
			assert matches_any([pattern], value) == (old == '*' || old.to_upper() == value.to_upper())
		}
	}
}

fn test_suffix_matches_labels_and_retains_url_dot_behavior() {
	for host in ['x', 'x.org', 'org', '.x.org', 'a.x.org', 'notx.org', 'X.ORG...', 'x.org:443'] {
		name := canonical_host(host)
		assert name == host.to_lower().trim_right('.')
		for suffix in ['x.org', 'org', 'longer.x.org'] {
			assert domain_suffix(name, suffix) == (name == suffix || name.ends_with('.' + suffix))
		}
	}
}

fn test_cidr_matches_only_ipv4_literals() ! {
	block := compile_cidr('192.0.2.0/24')!
	for ip in ['192.0.2.0', '192.0.2.255'] {
		assert matches_cidr(block, ip)
	}
	for host in ['192.0.3.0', '192.0.2', 'host.test', '::ffff:192.0.2.3'] {
		assert !matches_cidr(block, host)
	}
	if _ := compile_cidr('192.0.2.0/33') {
		assert false
	}
}

fn test_ipv4_lookup_preserves_parse_errors_and_mask_boundaries() ! {
	for host in ['0.0.0.0', '255.255.255.255', '10.0.0.1', '10.0.00.1', '10.0.0.256', '1.x.example',
		'::1', ''] {
		mut ip := IPv4Lookup{ host: host }
		for cidr in ['10.0.0.0/8', '255.255.255.255/32', '0.0.0.0/32', '0.0.0.0/0'] {
			block := compile_cidr(cidr)!
			assert ip.matches(block) == block.contains(host)
			assert ip.checked
		}
	}
}
