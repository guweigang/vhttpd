module executor

import vjsx
import os
import hy2
import app_variables
import egress
import sync
import log

@[heap]
struct EgressSnapshot {
	monitor &EgressMonitor  = &EgressMonitor{}
	matcher &egress.Matcher = egress.new_matcher([])
	proxies map[string]string
	tunnels map[string]hy2.Router
	enabled bool
	failed  bool
}

@[heap]
struct LiveEgress {
mut:
	mu      &sync.Mutex     = &sync.Mutex{}
	current &EgressSnapshot = &EgressSnapshot{}
	// Only the existing source refresh worker writes this field after startup.
	revision string
}

fn build_egress(policy app_variables.NetworkPolicy) !&EgressSnapshot {
	mut proxies := map[string]string{}
	mut tunnels := map[string]hy2.Router{}
	for id, profile in policy.profiles {
		if profile.kind != 'hy2' {
			proxies[id] = profile.proxy_url()
			continue
		}
		$if vhttpd_hy2 ? {
			tunnels[id] = hy2.Router{
				config: hy2.Config{
					server:      profile.values['server']
					server_name: profile.values['sni']
					password:    profile.values['password']
					ca_pem:      os.read_file(hy2_ca_file())!
				}
			}
		} $else {
			return error('network_unsupported')
		}
	}
	return &EgressSnapshot{ monitor: &EgressMonitor{ config: policy.health, report: egress.HealthReport{ active: policy.health.primary } }, matcher: egress.new_matcher(policy.rules), proxies: proxies, tunnels: tunnels, enabled: policy.rules.len > 0 }
}

fn (mut live LiveEgress) refresh(store app_variables.Store) {
	live.update(store) or {
		if live.current.failed { return }
		live.mu.@lock()
		live.current = &EgressSnapshot{ enabled: true, failed: true }
		live.mu.unlock()
		live.revision = 'unavailable'
		log.warn('[vhttpd] network policy unavailable, blocking outbound fetch until recovery')
	}
}

fn (mut live LiveEgress) update(store app_variables.Store) ! {
	revision, policy := store.network_update(live.revision)!
	if revision == live.revision { return }
	next := build_egress(policy)!
	recovered := live.current.failed
	live.mu.@lock()
	live.current = next
	live.mu.unlock()
	live.revision = revision
	if recovered { log.info('[vhttpd] network policy recovered') }
}

fn (live &LiveEgress) snapshot() &EgressSnapshot {
	mut guard := live.mu
	guard.@lock()
	defer { guard.unlock() }
	return live.current
}

// VJSX disables automatic redirects while a selector is installed. Only
// crossing that boundary needs a new lane, never a rule edit or rotation.
fn (live &LiveEgress) signature(source string) string {
	return if live.snapshot().enabled { source + '-egress' } else { source }
}

fn (live &LiveEgress) transport() vjsx.FetchGlobalsConfig {
	if !live.snapshot().enabled { return vjsx.FetchGlobalsConfig{} }
	return vjsx.FetchGlobalsConfig{
		proxy_selector: fn [live] (url string) !string {
			snapshot := live.snapshot()
			if snapshot.failed { return error('network_policy_unavailable') }
			mut matcher := snapshot.matcher
			decision := matcher.resolve(url)!
			id := snapshot.monitor.choose(decision.outbound)
			if id == 'REJECT' { return error('network_rejected') }
			if id == 'DIRECT' { return '' }
			return snapshot.connector(id, url, decision.host)
		}
	}
}

fn hy2_ca_file() string {
	return os.getenv_opt('VHTTPD_HY2_CA_FILE') or {
		$if macos {
			return '/etc/ssl/cert.pem'
		}
		return '/etc/ssl/certs/ca-certificates.crt'
	}
}
