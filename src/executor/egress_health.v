module executor

import app_variables
import egress
import net.http
import net.urllib
import time
import log
import sync

struct ProbeSlot {
mut:
	due     i64
	started i64
	waiting bool
	expired bool
	result  chan int = chan int{cap: 1}
}

@[heap]
struct EgressMonitor {
	config egress.HealthCheck
	guard  &sync.Mutex = &sync.Mutex{}
mut:
	primary ProbeSlot
	backup  ProbeSlot
	report  egress.HealthReport
}

fn (m &EgressMonitor) choose(id string) string {
	if id != m.config.primary || id == '' { return id }
	mut guard := m.guard
	guard.@lock()
	defer { guard.unlock() }
	return m.report.active
}

fn (s &EgressSnapshot) connector(id string, url string, host string) !string {
	if proxy := s.proxies[id] { return proxy }
	tunnel := s.tunnels[id] or { return error('network_unknown_exit') }
	address := tunnel.proxy_for(url, [host])!
	if address == '' { return error('network_unknown_exit') }
	return address
}

fn probe_network(s &EgressSnapshot, id string) !int {
	c := s.monitor.config
	target := urllib.parse(c.url)!
	address := s.connector(id, c.url, target.hostname().to_lower())!
	timeout := i64(c.timeout_s) * time.second
	response := http.fetch(
		url:            c.url
		method:         .get
		proxy:          http.new_http_proxy(address)!
		validate:       true
		allow_redirect: false
		max_retries:    1
		read_timeout:   timeout
		write_timeout:  timeout
	)!
	return response.status_code
}

fn run_probe(s &EgressSnapshot, id string, result chan int) {
	status := probe_network(s, id) or { 0 }
	result <- status
}

// One outstanding request per endpoint. Late replies are discarded. If the
// transport stalls, count another miss each interval without spawning more.
fn (mut slot ProbeSlot) tick(s &EgressSnapshot, id string, now i64) ?egress.Sample {
	c := s.monitor.config
	if slot.waiting {
		select {
			code := <-slot.result {
				slot.waiting = false
				if !slot.expired {
					elapsed := int(now - slot.started)
					return egress.Sample{
						ms:     elapsed
						status: if elapsed > c.timeout_s * 1000 {
							0
						} else {
							code
						}
					}
				}
			}
			else {
			}
		}
		if slot.waiting {
			if (!slot.expired && now - slot.started >= c.timeout_s * 1000) || now >= slot.due {
				if slot.expired { slot.due = now + c.interval_s * 1000 }
				slot.expired = true
				return egress.Sample{ ms: c.timeout_s * 1000 }
			}
			return none
		}
	}
	if now >= slot.due {
		slot.waiting = true
		slot.expired = false
		slot.started = now
		slot.due = now + c.interval_s * 1000
		spawn run_probe(s, id, slot.result)
	}
	return none
}

fn (live &LiveEgress) check_health(store app_variables.Store) {
	s := live.snapshot()
	mut m := s.monitor
	c := m.config
	if c.primary == '' { return }
	now := i64(time.sys_mono_now() / time.millisecond)
	primary := m.primary.tick(s, c.primary, now)
	backup := if c.backup != '' { m.backup.tick(s, c.backup, now) } else { ?egress.Sample(none) }
	if primary == none && backup == none { return }
	stamp := time.now().unix()
	m.guard.@lock()
	before := m.report.active
	if b := backup { m.report.observe(c, true, b, stamp) }
	if p := primary { m.report.observe(c, false, p, stamp) }
	report := m.report
	m.guard.unlock()
	if before != report.active {
		log.info('[vhttpd] network route changed from ${before} to ${report.active}')
	}
	store.publish_health(live.revision, report) or { log.warn('[vhttpd] network status write failed') }
}
