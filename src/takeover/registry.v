module takeover

import relay
import app_meta
import sync

// Ephemeral, attachment-owned account selection. Never persisted or restored
// on reconnect: a new connection requires an explicit new start operation.
pub struct Lease {
pub:
	id              string
	app_id          string
	application_id  string
	installation_id string
	local_engine_id string
	accounts        []string
	relay_id        string
	route           string
	expires_ms      i64
	binding         relay.CarrierDispatchPlan
}

@[heap]
pub struct Registry {
mut:
	mu        sync.Mutex
	leases    map[string]Lease
	in_flight int
}

fn (mut r Registry) prune_expired_unlocked(now i64) {
	mut stale := []string{}
	for id, lease in r.leases {
		if lease.expires_ms <= now || !lease.binding.is_current() {
			stale << id
		}
	}
	for id in stale {
		r.leases.delete(id)
	}
}

fn lease_accounts_overlap(a []string, b []string) bool {
	for item in a {
		if item in b {
			return true
		}
	}
	return false
}

pub fn (mut r Registry) start(lease Lease, now i64) ! {
	if lease.application_id != '' || lease.installation_id != '' {
		if !app_meta.valid_id(lease.application_id) || !app_meta.valid_id(lease.installation_id) || lease.local_engine_id == '' {
			return error('takeover_invalid_application_identity')
		}
	}
	if lease.id == '' || lease.app_id == '' || lease.accounts.len == 0 || lease.accounts.len > 16 || lease.accounts.any(it == '' || it.len > 128) || lease.expires_ms <= now || lease.expires_ms > now + 900000 || !lease.binding.is_current() {
		return error('takeover_invalid_lease')
	}
	r.mu.@lock()
	defer { r.mu.unlock() }
	r.prune_expired_unlocked(now)
	for _, old in r.leases {
		if old.app_id == lease.app_id && old.application_id == lease.application_id
			&& old.installation_id == lease.installation_id
			&& lease_accounts_overlap(old.accounts, lease.accounts) {
			return error('takeover_already_active')
		}
	}
	r.leases[lease.id] = lease
}

pub fn (mut r Registry) status(now i64) ?Lease {
	r.mu.@lock()
	defer { r.mu.unlock() }
	r.prune_expired_unlocked(now)
	mut ids := r.leases.keys()
	if ids.len == 0 {
		return none
	}
	ids.sort()
	return r.leases[ids[0]]
}

pub fn (mut r Registry) status_for_carrier(carrier_id string, now i64) ?Lease {
	r.mu.@lock()
	defer { r.mu.unlock() }
	r.prune_expired_unlocked(now)
	mut ids := r.leases.keys()
	ids.sort()
	for id in ids {
		lease := r.leases[id]
		if lease.binding.carrier_id == carrier_id {
			return lease
		}
	}
	return none
}

pub fn (mut r Registry) has_active(now i64) bool {
	r.mu.@lock()
	defer { r.mu.unlock() }
	r.prune_expired_unlocked(now)
	return r.leases.len > 0
}

pub fn (mut r Registry) has_identity_bound(now i64) bool {
	r.mu.@lock()
	defer { r.mu.unlock() }
	r.prune_expired_unlocked(now)
	for _, lease in r.leases {
		if lease.application_id != '' {
			return true
		}
	}
	return false
}

pub fn (mut r Registry) stop(id string, carrier_id string) ! {
	r.mu.@lock()
	defer { r.mu.unlock() }
	lease := r.leases[id] or {
		if r.leases.len == 0 {
			return
		}
		return error('takeover_owner_changed')
	}
	if lease.binding.carrier_id != carrier_id {
		return error('takeover_owner_changed')
	}
	r.leases.delete(id)
}

// No match means remote execution is safe. Once admitted, errors must never
// turn into a remote fallback, including failures before a send is confirmed.
pub fn (mut r Registry) admit(app_id string, account string, now i64) !Lease {
	return r.admit_identity(app_id, account, '', '', now)
}

pub fn (mut r Registry) admit_identity(app_id string, account string, application_id string, installation_id string, now i64) !Lease {
	r.mu.@lock()
	defer { r.mu.unlock() }
	r.prune_expired_unlocked(now)
	mut ids := r.leases.keys()
	ids.sort()
	for id in ids {
		lease := r.leases[id]
		if lease.app_id != app_id || account !in lease.accounts {
			continue
		}
		if lease.application_id != '' && (application_id != lease.application_id || installation_id != lease.installation_id) {
			continue
		}
		if r.in_flight >= 8 { return error('takeover_busy') }
		r.in_flight++
		return lease
	}
	return Lease{}
}

pub fn (mut r Registry) finish() {
	r.mu.@lock()
	r.in_flight--
	r.mu.unlock()
}

// The receiver also bounds work independently of the sending hub.
pub fn (mut r Registry) begin_execution() ! {
	r.mu.@lock()
	defer { r.mu.unlock() }
	if r.in_flight >= 8 { return error('takeover_busy') }
	r.in_flight++
}

pub fn (mut r Registry) executions() int {
	r.mu.@lock()
	defer { r.mu.unlock() }
	return r.in_flight
}
