module app_variables

import crypto.rand
import encoding.binary
import crypto.sha256
import json2 as json
import time

struct DeviceGrant {
	challenge string
	audience  string
	pin       string
	expires   i64
mut:
	state   string
	owner   string
	session string
}

// One bounded, installation-scoped queue. A public challenge never
// authenticates the requesting browser. Only its creator knows the verifier.
fn (s Store) device_access(op string, auth string, input map[string]string) !string {
	if !s.declares('managed_identity_issuer') { return error('unauthorized') }
	mut key := input['challenge']
	if op in ['identity_pair_claim', 'identity_pair_cancel'] {
		secret := input['verifier']
		if secret.len != 64 || !secret.bytes().all(it.is_hex_digit()) {
			return error('invalid_verifier')
		}
		key = sha256.hexhash(secret)
	}
	if key.len != 64 || !key.bytes().all(it.is_hex_digit()) { return error('invalid_challenge') }
	mut owner := ''
	mut session := ''
	if op in ['identity_pair_approve', 'identity_pair_reject'] {
		owner = s.pk_owner(auth)!.workspace
		if owner != input['expected'] { return error('account_changed') }
		session = sha256.hexhash(auth[7..])
	}
	audience := input['audience']
	now := time.now().unix()
	mut db := s.open()!
	mut output := &GrantResult{}
	db.update('device_grants', s.key, fn [now, key, op, audience, owner, session, mut output] (raw string) !string {
		mut items := if raw == '' { []DeviceGrant{} } else { json.decode[[]DeviceGrant](raw)! }
		items = items.filter(it.expires > now)
		if op == 'identity_pair_create' {
			if audience.len == 0 || audience.len > 48 || !audience.bytes().all(it.is_alnum() || it == `-`) || items.len >= 512 || items.any(it.challenge == key) {
				return error('invalid_pair')
			}
			pin := (binary.big_endian_u32(rand.bytes(4)!) % 100000000).str()
			items << DeviceGrant{ challenge: key, audience: audience, pin: '0'.repeat(8 - pin.len) + pin, expires: now + 180, state: 'pending' }
		}
		for mut item in items {
			if item.challenge != key { continue }
			match op {
				'identity_pair_approve', 'identity_pair_reject' {
					if item.state != 'pending' { return error('pair_closed') }
					item.state = if op == 'identity_pair_approve' { 'approved' } else { 'rejected' }
					item.owner = owner
					item.session = session
				}
				'identity_pair_cancel' { item.state = 'cancelled' }
				'identity_pair_claim' {
					if item.state == 'approved' {
						item.state = 'claimed'
					} else if item.state == 'claimed' {
						return error('pair_closed')
					}
				}
				'identity_pair_status', 'identity_pair_create' {}
				else { return error('invalid_action') }
			}
			output.value = *item
			// Discard references to the approving session after consumption.
			if item.state !in ['pending', 'approved'] {
				item.owner = ''
				item.session = ''
			}
			return json.encode(items)
		}
		return error('pair_expired')
	})!
	result := output.value
	if result.state == 'claimed' && op == 'identity_pair_claim' {
		scoped := s.for_workspace(result.owner)!
		token := scoped.new_token('login')!
		digest := result.session
		db.update('managed', scoped.key, fn [scoped, token, digest, now] (raw string) !string {
			mut a := scoped.decode_managed(raw)!
			if !a.logins.any(it.digest == digest && it.expires > now) {
				return error('session_expired')
			}
			a.add_login(token, now)
			a.logins[a.logins.len - 1] = Login{ ...a.logins.last(), paired: true }
			return scoped.encode_managed(a)!
		})!
		scoped.audit('owner', op, 'ok') or {}
		return json.encode({
			'token': token
			'state': 'claimed'
		})
	}
	return json.encode({
		'state':    result.state
		'pin':      result.pin
		'audience': result.audience
		'expires':  result.expires.str()
	})
}

struct GrantResult {
mut:
	value DeviceGrant
}

// Use a separate namespace for public device IDs. Never return token digests.
fn (s Store) identity_devices(op string, auth string, input map[string]string) !string {
	scoped := s.pk_owner(auth)!
	current := sha256.hexhash(auth[7..])
	now := time.now().unix()
	if op == 'identity_devices' {
		state := scoped.managed_state()!
		return json.encode(state.logins.filter(it.expires > now).map({
			'id':      sha256.hexhash('device:' + it.digest)[..24]
			'current': (it.digest == current).str()
			'paired':  it.paired.str()
			'expires': it.expires.str()
			'fresh':   (it.recent_until() > now).str()
            'verified_until': it.recent_until().str()
		}))
	}
	id := input['id']
	mut db := scoped.open()!
	db.update('managed', scoped.key, fn [scoped, current, id, now] (raw string) !string {
		mut state := scoped.decode_managed(raw)!
		if !state.logins.any(it.digest == current && it.expires > now && it.recent_until() > now) {
			return error('reauth_required')
		}
		state.logins = state.logins.filter(it.digest == current || (id != 'others' && sha256.hexhash('device:' + it.digest)[..24] != id))
		return scoped.encode_managed(state)!
	})!
	scoped.audit('owner', op, 'ok') or {}
	return '{"ok":true}'
}
