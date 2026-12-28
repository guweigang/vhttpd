module egress

fn test_health_thresholds_and_no_direct_fallback() ! {
	c := HealthCheck{ primary: 'jp', backup: 'us', url: 'https://example.org/health', failures: 2, successes: 2, expected: 401 }
	c.validate(compile('DOMAIN,example.org,jp')!)!
	mut r := HealthReport{ active: c.primary }
	good := Sample{ status: 401, ms: 40 }
	bad := Sample{}
	r.observe(c, true, good, 1)
	r.observe(c, false, bad, 2)
	assert r.active == 'jp'
	r.observe(c, false, bad, 3)
	assert r.active == 'us'
	r.observe(c, false, good, 4)
	assert r.active == 'us'
	r.observe(c, false, bad, 5)
	r.observe(c, true, bad, 6)
	r.observe(c, true, bad, 7)
	assert r.active == 'REJECT'
	r.observe(c, false, good, 8)
	r.observe(c, false, good, 9)
	assert r.active == 'jp'
	assert r.switches == 3 && r.switched_at == 9
	assert r.primary.failures == 0 && r.primary.ms == 40
}

fn test_probe_validation() ! {
	rules := compile('DOMAIN,api.test,edge')!
	for url in ['http://api.test', 'https://user@api.test', 'https://api.test/login?key=x',
		'https://elsewhere.test', 'https://api.test:80/'] {
		if _ := (HealthCheck{ primary: 'edge', url: url }).validate(rules) {
			assert false, url
		}
	}
}
