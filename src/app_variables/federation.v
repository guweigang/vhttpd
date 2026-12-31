module app_variables

import crypto.hmac
import crypto.rand
import crypto.sha256
import json2 as json
import time

// The trusted server handler supplies a high entropy, audience-specific
// credential from a back-channel exchange. Never accept a browser subject.
fn (s Store) federated_access(op string, auth string, input map[string]string) !string {
	if !s.hosted() || !s.managed_access() || !s.declares('managed_federation') {
		return error('federation_disabled')
	}
	s.managed_check()!
	if s.declares('managed_single_identity') { return s.single_identity(op, auth, input)! }
	if op in ['identity_devices','identity_revoke'] && s.declares('managed_identity_issuer'){return s.identity_devices(op,auth,input)!}
 if op.starts_with('identity_pair_') {return s.device_access(op,auth,input)!}
 if op=='identity_recovery' && s.declares('managed_identity_issuer') {
  scoped:=s.pk_owner(auth)!
  secret:=scoped.workspace+'-'+rand.bytes(24)!.hex()
  mut store:=s.open()!
  store.update('managed',scoped.key,fn [scoped,secret,auth](raw string)!string{
   mut a:=scoped.decode_managed(raw)!
   if a.authenticate(auth)!='owner'{return error('unauthorized')}
   a.recovery=sha256.hexhash(secret)
   return scoped.encode_managed(a)!
  })!
  return json.encode({'recovery':secret})
 }
 proof := input['proof']
	mut db := s.open()!
	if op == 'identity_create' && s.declares('managed_identity_issuer') {
		id := rand.bytes(12)!.hex()
		scoped := s.for_workspace(id)!
		token := scoped.new_token('login')!
		mut state := ManagedState{ owner: sha256.hexhash(rand.bytes(32)!.hex()) }
		state.add_login(token, time.now().unix())
		value := scoped.encode_managed(state)!
		db.update('managed', scoped.key, fn [value] (raw string) !string {
			if raw != '' { return error('already_initialized') }
			return value
		})!
		return json.encode({
			'token': token
		})
	}
	if proof.len != 64 || !proof.bytes().all(it.is_hex_digit()) { return error('unauthorized') }
	index := sha256.hexhash(s.key + ':external:' + proof)
	if op == 'identity_bind' {
		scoped := s.pk_owner(auth)!
		id := scoped.workspace
		db.update('identities', index, fn [index, id] (raw string) !string {
			if raw != '' && vault_open(raw, index)! != id { return error('identity_conflict') }
			return vault_seal(id, index)!
		})!
		db.update('managed', scoped.key,fn [scoped,index,auth](raw string)!string{
            mut a:=scoped.decode_managed(raw)!
            if a.authenticate(auth)!='owner'{return error('unauthorized')}
            if index !in a.enabled_proofs{a.enabled_proofs<<index}
            return scoped.encode_managed(a)!
        })!
        scoped.audit('owner', op, 'ok') or {}
		return '{"ok":true}'
	}
	if op == 'identity_verify' && s.declares('managed_identity_issuer') {
		scoped := s.pk_owner(auth)!
		entry := db.get('identities', index) or { return error('identity_mismatch') }
		if vault_open(entry.value, index)! != scoped.workspace { return error('identity_mismatch') }
		db.update('managed', scoped.key, fn [scoped, index, auth] (raw string) !string {
			mut state := scoped.decode_managed(raw)!
			if state.social_paused && index !in state.enabled_proofs { return error('identity_mismatch') }
			state.verify_session(auth, time.now().unix())!
			return scoped.encode_managed(state)!
		})!
		scoped.audit('owner', op, 'ok') or {}
		return '{"ok":true}'
	}
	if op != 'identity_login' { return error('invalid_action') }
	entry := db.get('identities', index) or { return error('identity_unlinked') }
	scoped := s.for_workspace(vault_open(entry.value, index)!)!
	token := scoped.new_token('login')!
	now := time.now().unix()
	db.update('managed', scoped.key, fn [scoped, token, now,index] (raw string) !string {
		mut state := scoped.decode_managed(raw)!
		if state.owner == '' || (state.social_paused && index !in state.enabled_proofs) { return error('unauthorized') }
		state.add_login(token, now)
		return scoped.encode_managed(state)!
	})!
	scoped.audit('owner', op, 'ok') or {}
	return json.encode({
		'token': token
	})
}

// A single-provider relying party keeps the authoritative binding in the
// workspace vault. The reverse index is only a locator, never a login grant.
fn (s Store) single_identity(op string, auth string, input map[string]string) !string {
	mut db := s.open()!
	if op == 'identity_info' {
		scoped := s.pk_owner(auth)!
		state := scoped.managed_state()!
		return json.encode({
			'account': state.identity_label
		})
	}
	if op == 'identity_unbind' {
		scoped := s.pk_owner(auth)!
		key := input['recovery']
		expected := input['account']
		state := scoped.managed_state()!
		index := state.identity_index
		if index == '' || expected != state.identity_label { return error('binding_changed') }
		digest := sha256.hexhash(auth[7..])
		db.update('managed', scoped.key, fn [scoped, key, index, digest] (raw string) !string {
			mut current := scoped.decode_managed(raw)!
			if current.identity_index != index { return error('binding_changed') }
			if key.len != 92 || !key.starts_with('ws_' + scoped.workspace + '_')
				|| !hmac.equal(current.owner.bytes(), sha256.hexhash(key).bytes()) {
				return error('invalid_recovery')
			}
			current.identity_index = ''
			current.identity_label = ''
			current.logins = current.logins.filter(it.digest == digest)
			return scoped.encode_managed(current)!
		})!
		scoped.release_identity(index)!
		scoped.audit('owner', op, 'ok') or {}
		return '{"ok":true}'
	}
	proof := input['proof']
	label := input['account']
	if proof.len != 64 || !proof.bytes().all(it.is_hex_digit()) || label.len != 24
		|| !label.bytes().all(it.is_hex_digit()) {
		return error('unauthorized')
	}
	index := sha256.hexhash(s.key + ':external:' + proof)
	now := time.now().unix()
	if op == 'identity_bind' {
		scoped := s.pk_owner(auth)!
		id := scoped.workspace
		state := scoped.managed_state()!
		if state.identity_index != '' && state.identity_index != index {
			return error('already_bound')
		}
		db.update('identities', index, fn [index, id] (raw string) !string {
			if raw != '' && vault_open(raw, index)! !in [id, '-'] {
				return error('identity_conflict')
			}
			return vault_seal(id, index)!
		})!
		db.update('managed', scoped.key, fn [scoped, index, label] (raw string) !string {
			mut current := scoped.decode_managed(raw)!
			if current.identity_index != '' && current.identity_index != index {
				return error('already_bound')
			}
			current.identity_index = index
			current.identity_label = label
			return scoped.encode_managed(current)!
		}) or {
			if state.identity_index == '' { scoped.release_identity(index) or {} }
			return err
		}
		scoped.audit('owner', op, 'ok') or {}
		return '{"ok":true}'
	}
	if op != 'identity_login' { return error('invalid_action') }
	entry := db.get('identities', index) or { return error('identity_unlinked') }
	id := vault_open(entry.value, index)!
	if id == '-' { return error('identity_unlinked') }
	scoped := s.for_workspace(id)!
	token := scoped.new_token('login')!
	db.update('managed', scoped.key, fn [scoped, index, label, token, now] (raw string) !string {
		mut current := scoped.decode_managed(raw)!
		if current.owner == '' || current.identity_index != index || current.identity_label != label {
			return error('identity_unlinked')
		}
		current.add_login(token, now)
		return scoped.encode_managed(current)!
	})!
	scoped.audit('owner', op, 'ok') or {}
	return json.encode({
		'token': token
	})
}

fn (s Store) release_identity(index string) ! {
	mut db := s.open()!
	id := s.workspace
	db.update('identities', index, fn [index, id] (raw string) !string {
		if raw == '' || vault_open(raw, index)! != id { return raw }
		return vault_seal('-', index)!
	})!
}
