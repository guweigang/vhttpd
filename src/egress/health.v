module egress

import net.urllib

// One explicit primary/standby path per app. No implicit direct fallback.
pub struct HealthCheck {
pub mut:
	primary    string
	backup     string
	url        string
	expected   int = 200
	interval_s int = 60
	timeout_s  int = 8
	failures   int = 3
	successes  int = 2
}

pub fn (c HealthCheck) validate(rules []Rule) ! {
	if c.primary == '' {
		if c.backup != '' || c.url != '' { return error('network_invalid_health') }
		return
	}
	if c.primary == c.backup || c.primary in ['DIRECT', 'REJECT'] || c.backup in [
		'DIRECT',
		'REJECT',
	]
		|| c.expected !in 200 .. 600 || c.interval_s !in 5 .. 3601 || c.timeout_s !in 1 .. 31
		|| c.timeout_s >= c.interval_s || c.failures !in 1 .. 11 || c.successes !in 1 .. 11
		|| c.url.len > 512 || !c.url.starts_with('https://') || c.url.contains_any('@?#\\')
		|| c.url.bytes().any(it <= 32 || it >= 127) {
		return error('network_invalid_health')
	}
	u := urllib.parse(c.url) or { return error('network_invalid_health') }
	if !valid_domain(u.hostname()) || u.port() !in ['', '443'] {
		return error('network_invalid_health')
	}
	d := route(rules, c.url) or { return error('network_invalid_health') }
	if d.outbound != c.primary { return error('network_invalid_health') }
}

pub struct Sample {
pub:
	status int
	ms     int
}

pub struct Endpoint {
pub mut:
	state     string = 'unknown'
	status    int
	ms        int
	last      i64
	failures  int
	successes int
}

pub struct HealthReport {
pub mut:
	primary     Endpoint
	backup      Endpoint
	active      string
	switched_at i64
	switches    int
	stale       bool
}

fn (mut e Endpoint) observe(c HealthCheck, sample Sample, now i64) {
	e.last = now
	e.ms = sample.ms
	e.status = sample.status
	if sample.status == c.expected {
		e.failures = 0
		e.successes++
		if e.state == 'unknown' || e.successes >= c.successes { e.state = 'up' }
	} else {
		e.successes = 0
		e.failures++
		if e.failures >= c.failures { e.state = 'down' }
	}
}

pub fn (mut r HealthReport) observe(c HealthCheck, backup bool, sample Sample, now i64) {
	if backup { r.backup.observe(c, sample, now) } else { r.primary.observe(c, sample, now) }
	next := if r.primary.state != 'down' {
		c.primary
	} else if c.backup != '' && r.backup.state == 'up' {
		c.backup
	} else {
		'REJECT'
	}
	if r.active != '' && next != r.active {
		r.switched_at = now
		r.switches++
	}
	r.active = next
}
