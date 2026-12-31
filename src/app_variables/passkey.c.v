module app_variables

import crypto.hmac
import crypto.rand
import crypto.sha256
import encoding.base64
import encoding.binary
import json2 as json
import time

$if passkeys ? {
	#flag darwin -I/opt/homebrew/opt/libfido2/include
	#flag darwin -I/opt/homebrew/opt/openssl/include
	#flag darwin -L/opt/homebrew/opt/libfido2/lib
	#flag -lfido2
	#include "@VMODROOT/src/app_variables/passkey.h"
}

fn C.vh_passkey_extract(&u8, uint, &u8, uint, &u8) int
fn C.vh_passkey_verify(&u8, uint, &u8, uint, &u8, uint, &u8, &u8) int

struct Passkey {
	id         string
	public_key string
	handle     string
	origin     string
	created    i64
	counter    u32
}

struct PasskeyChallenge {
	nonce   string
	origin  string
	binding string
	expires i64
}

struct PasskeyClient {
	kind      string @[json: 'type']
	challenge string
	origin    string
	cross     bool @[json: 'crossOrigin']
}

fn pk_encode(data []u8) string {
	return base64.url_encode(data).trim_right('=')
}

fn pk_decode(value string, limit int) ![]u8 {
	if value.len == 0 || value.len > limit || value.len % 4 == 1 || !value.bytes().all(it.is_alnum() || it == `-` || it == `_`) {
		return error('invalid_passkey')
	}
	decoded := base64.url_decode(value + '='.repeat((4 - value.len % 4) % 4))
	if pk_encode(decoded) != value { return error('invalid_passkey') }
	return decoded
}

// One installation-wide, bounded set. Discoverable credentials identify the
// workspace only after navigator.credentials.get returns the user handle.
fn (s Store) challenge(nonce string, origin string, binding string, issue bool) ! {
	mut db := s.open()!
	now := time.now().unix()
	db.update('challenges', s.key, fn [nonce, origin, binding, issue, now] (raw string) !string {
		mut entries := if raw == '' {
			[]PasskeyChallenge{}
		} else {
			json.decode[[]PasskeyChallenge](raw)!
		}
		entries = entries.filter(it.expires > now)
		if issue {
			if entries.len >= 512 { return error('too_many_challenges') }
			entries << PasskeyChallenge{ nonce: nonce, origin: origin, binding: binding, expires: now + 120 }
		} else {
			before := entries.len
			entries = entries.filter(it.nonce != nonce || it.origin != origin || it.binding != binding)
			if entries.len == before { return error('challenge_expired') }
		}
		return json.encode(entries)
	})!
}

fn (s Store) pk_scope(handle string) !Store {
	if handle.len != 56 || !handle.bytes().all(it.is_hex_digit()) { return error('unauthorized') }
	if !s.hosted() { return s }
	return s.for_workspace(handle[..24])!
}

fn (s Store) pk_owner(auth string) !Store {
	scoped := s.authorized_scope(auth)!
	if scoped.local_principal(auth) != 'owner' { return error('unauthorized') }
	return scoped
}

fn (s Store) pk_access(op string, auth string, input map[string]string) !string {
	$if passkeys ? {
		if !s.managed_access() || !s.declares('managed_passkeys') {
			return error('passkeys_disabled')
		}
		origin := input['origin']
		rp := origin.all_after('://').all_before(':')
		if s.hosted() {
			if rp == '' || origin != 'https://' + s.policy('managed_public_host') {
				return error('invalid_origin')
			}
		} else if rp != 'localhost' || !(origin.starts_with('http://localhost:') || origin.starts_with('https://localhost:')) || !origin.all_after_last(':').is_int() {
			return error('invalid_origin')
		}
		if op == 'passkey_list' || op == 'passkey_remove' {
			scoped := s.pk_owner(auth)!
			if op == 'passkey_list' {
				state := scoped.managed_state()!
				return json.encode(state.passkeys.filter(it.origin == origin).map({
					'id':      it.id
					'created': it.created.str()
				}))
			}
			mut db := scoped.open()!
			id := input['id']
			db.update('managed', scoped.key, fn [scoped, auth, id, origin] (raw string) !string {
				mut state := scoped.decode_managed(raw)!
				if state.authenticate(auth) != 'owner' || !state.passkeys.any(it.id == id && it.origin == origin) {
					return error('unauthorized')
				}
				state.passkeys = state.passkeys.filter(it.id != id || it.origin != origin)
				return scoped.encode_managed(state)!
			})!
			if scoped.hosted() { scoped.audit('owner', op, 'ok') or {} }
			return '{"ok":true}'
		}
		verifying := op in ['passkey_verify_begin', 'passkey_verify_finish']
		if verifying { s.pk_owner(auth)! }
		recovering := op in ['passkey_recover_begin','passkey_recover_finish']
        secret:=input['recovery']
        mut recovery_id:=''
        if recovering {
            if !s.declares('managed_identity_issuer') || secret.len!=73 || secret[24]!=45 {return error('invalid_recovery')}
            recovery_id=secret[..24]
            candidate:=s.for_workspace(recovery_id)!
            if !hmac.equal(candidate.managed_state()!.recovery.bytes(),sha256.hexhash(secret).bytes()){return error('invalid_recovery')}
        }
        register := recovering || op in ['passkey_enroll', 'passkey_register']
		binding := if verifying { 'verify:' + sha256.hexhash(auth) } else if recovering { "recovering:"+sha256.hexhash(secret) } else if register { sha256.hexhash(auth) } else { 'get' }
		if op in ['passkey_verify_begin', 'passkey_begin', 'passkey_enroll','passkey_recover_begin'] {
			mut handle := ''
			if recovering {handle=recovery_id+rand.bytes(16)!.hex()} else if register {
				scoped := s.pk_owner(auth)!
				if scoped.managed_state()!.passkeys.len >= 12 { return error('passkey_limit') }
				handle = (if scoped.workspace == '' {
					sha256.hexhash(scoped.key)[..24]
				} else {
					scoped.workspace
				}) + rand.bytes(16)!.hex()
			}
			nonce := pk_encode(rand.bytes(32)!)
			s.challenge(nonce, origin, binding + handle, true)!
			return json.encode({
				'challenge': nonce
				'rp':        rp
				'handle':    handle
			})
		}
		if !verifying && !recovering && op !in ['passkey_register', 'passkey_login'] { return error('invalid_action') }
		handle := input['handle']
		scoped := s.pk_scope(handle)!
		if verifying && s.pk_owner(auth)!.key != scoped.key { return error('identity_mismatch') }
		client := pk_decode(input['client'], 8192)!
		info := json.decode[PasskeyClient](client.bytestr())!
		kind := if register { 'webauthn.create' } else { 'webauthn.get' }
		if info.kind != kind || info.origin != origin || info.cross || info.challenge.len != 43 {
			return error('invalid_passkey')
		}
		s.challenge(info.challenge, origin, if register { binding + handle } else { binding }, false)!
		data := pk_decode(input['data'], 16384)!
		id := input['id']
		raw_id := pk_decode(id, 1366)!
		if data.len < 37 || data[..32] != sha256.sum(rp.bytes()) || data[32] & 5 != 5 || (data[32] & 16 != 0 && data[32] & 8 == 0) || (data[32] & 64 != 0) != register {
			return error('invalid_passkey')
		}
		count := binary.big_endian_u32(data[33..37])
		now := time.now().unix()
		mut db := scoped.open()!
		if register {
			if (recovering && scoped.workspace!=recovery_id) || (!recovering && s.pk_owner(auth)!.key != scoped.key) { return error('unauthorized') }
			pubkey := []u8{len: 64}
			if C.vh_passkey_extract(data.data, data.len, raw_id.data, raw_id.len, pubkey.data) != 1 {
				return error('invalid_passkey')
			}
			cred := Passkey{ id: id, public_key: pk_encode(pubkey), handle: handle, origin: origin, created: now, counter: count }
			if recovering {
                next:=recovery_id+'-'+rand.bytes(24)!.hex()
                token:=scoped.new_token('login')!
                db.update('managed',scoped.key,fn [scoped,secret,cred,next,token,now](raw string)!string{
                    mut a:=scoped.decode_managed(raw)!
                    if !hmac.equal(a.recovery.bytes(),sha256.hexhash(secret).bytes()){return error('invalid_recovery')}
                    a.logins=[]
                    a.passkeys=[cred]
                    a.social_paused=true
                    a.enabled_proofs=[]
                    a.recovery=sha256.hexhash(next)
                    a.add_login(token,now)
                    return scoped.encode_managed(a)!
                })!
                scoped.audit('owner',op,'ok') or {}
                return json.encode({'token':token,'recovery':next})
            }
            db.update('managed', scoped.key, fn [scoped, auth, cred] (raw string) !string {
				mut a := scoped.decode_managed(raw)!
				if a.authenticate(auth) != 'owner' || a.passkeys.len >= 12 || a.passkeys.any(it.id == cred.id) {
					return error('unauthorized')
				}
				a.passkeys << cred
				return scoped.encode_managed(a)!
			})!
			if scoped.hosted() { scoped.audit('owner', op, 'ok') or {} }
			return '{"ok":true}'
		}
		sig := pk_decode(input['signature'], 256)!
		token := scoped.new_token('login')!
		db.update('managed', scoped.key, fn [scoped, id, handle, origin, count, sig, data, client, rp, token, now, verifying, auth] (raw string) !string {
			mut a := scoped.decode_managed(raw)!
			for i, p in a.passkeys {
				if p.id != id || p.origin != origin || p.handle != handle { continue }
				pk := pk_decode(p.public_key, 88)!
				if pk.len != 64 || (p.counter != 0 && count <= p.counter) || C.vh_passkey_verify(data.data, data.len, client.data, client.len, sig.data, sig.len, pk.data, rp.str) != 1 {
					return error('unauthorized')
				}
				a.passkeys[i] = Passkey{ ...p, counter: count }
				if verifying { a.verify_session(auth, now)! } else { a.add_login(token, now) }
				return scoped.encode_managed(a)!
			}
			return error('unauthorized')
		})!
		if verifying {
			if scoped.hosted() { scoped.audit('owner', op, 'ok') or {} }
			return '{"ok":true}'
		}
		if scoped.hosted() { scoped.audit('owner', 'login', 'ok') or {} }
		return json.encode({
			'token': token
		})
	}
	return error('passkeys_disabled')
}
