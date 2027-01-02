module app_variables

import crypto.hmac
import crypto.rand
import crypto.sha256
import json2 as json
import os
import time

// Installation-local data, separate from deployable variables and versioned DBs.
struct Grant {
	id      string
	name    string
	digest  string
	issued  i64
	revoked i64
}

struct ManagedState {
mut:
 recovery string
 social_paused bool
 enabled_proofs []string
 identity_index string
 identity_label string
 passkeys []Passkey
	logins []Login
	owner    string
	clients  []Grant
	settings map[string]string
}

struct PublicGrant {
	id      string
	name    string
	issued  i64
	revoked i64
}

struct ManagedView {
	workspace_id string
	owner      bool
	principal  string
	clients    []PublicGrant
	settings   map[string]string
	configured bool
}

pub fn (s Store) managed_access() bool {
	return s.declares('mcp_managed_access')
}

fn (s Store) managed_check() ! {
	if !s.managed_access() || s.root == '' || s.key == '' { return error('access_disabled') }
	dir := os.join_path(s.root, 'managed')
	if os.is_link(dir) || os.is_link(os.join_path(dir, s.key + '.json')) {
		return error('unsafe_access_store')
	}
}

fn (s Store) managed_state() !ManagedState {
	s.managed_check()!
	mut db := s.open()!
	entry := db.get('managed', s.key) or {
		if err.msg().starts_with('admin_state_store_key_missing:') && !os.exists(os.join_path(s.root, 'managed', s.key + '.json')) {
			return ManagedState{}
		}
		return error('access_unavailable')
	}
	return s.decode_managed(entry.value)!
}

fn (a &ManagedState) authenticate(auth string) string {
	if !auth.starts_with('Bearer ') || auth.len <= 7 || auth.len > 200 { return '' }
	hash := sha256.hexhash(auth[7..]).bytes()
	if (auth.starts_with('Bearer ss_') && a.login_valid(hash)) || (!auth.starts_with('Bearer ws_') && hmac.equal(a.owner.bytes(), hash)) { return 'owner' }
	for client in a.clients {
		if client.revoked == 0 && hmac.equal(client.digest.bytes(), hash) { return client.id }
	}
	return ''
}

fn (s Store) local_principal(auth string) string {
	state := s.managed_state() or { return '' }
	return state.authenticate(auth)
}

pub fn (s Store) managed_mail() !map[string]string {
	state := s.managed_state()!
	mut values := map[string]string{}
	for k, v in state.settings {
		if k.starts_with('mail_') { values[k[5..]] = v }
	}
	return values
}

// Called by trusted application code. Authorization is repeated under the write
// lock to prevent racing first ownership claims or token rotations.
fn (s Store) local_access(op string, auth string, input map[string]string) !string {
	state := s.managed_state()!
	who := state.authenticate(auth)
	if op == 'status' {
		return json.encode({
			'initialized': state.owner != ''
		})
	}
	if op == 'view' {
		if who == '' { return error('unauthorized') }
		mut grants := []PublicGrant{}
		mut settings := map[string]string{}
		if who == 'owner' {
			for c in state.clients {
				grants << PublicGrant{ id: c.id, name: c.name, issued: c.issued, revoked: c.revoked }
			}
		}
		for k, v in state.settings {
			if k != 'mail_password' && (who == 'owner' || k in ['mail_address', 'contacts']) {
				settings[k] = v
			}
		}
		return json.encode(ManagedView{ workspace_id:s.workspace, owner: who == 'owner', principal: who, clients: grants, settings: settings, configured: state.settings['mail_password'] != '' })
	}
	if op !in ['claim','login'] && who != 'owner' { return error('forbidden') }
	token := s.new_token(op)!
	new_id := 'client_' + rand.bytes(12)!.hex()
	now := time.now().unix()
	mut db := s.open()!
	db.update('managed', s.key, fn [s,op, auth, input, token, new_id, now] (raw string) !string {
		mut a := if raw == '' { ManagedState{} } else { s.decode_managed(raw)! }
		if op !in ['claim','login'] && a.authenticate(auth) != 'owner' { return error('forbidden') }
		match op {
			'claim' {
				if raw != '' || a.owner != '' { return error('already_initialized') }
				if s.hosted() {
					if !auth.starts_with('Bearer ws_') {return error('invalid_owner_key')}
				} else if auth.len != 71 || !auth.starts_with('Bearer ') || !auth[7..].bytes().all(it.is_hex_digit()) {
					return error('invalid_owner_key')
				}
				a.owner = sha256.hexhash(auth[7..])
			}
			'login' {
				if !auth.starts_with('Bearer ') || auth.len<8 || auth.len>200 || (s.hosted() && !auth.starts_with('Bearer ws_')) || !hmac.equal(a.owner.bytes(),sha256.hexhash(auth[7..]).bytes()) {return error('unauthorized')}
                a.add_login(token,now)
			}
			'logout' {
				digest := sha256.hexhash(auth[7..])
				a.logins = a.logins.filter(it.digest != digest)
			}
			'issue', 'rename' {
				mut index := -1
				if op == 'rename' {
					for i, c in a.clients {
						if c.id == input['id'] && c.revoked == 0 {
							index = i
							break
						}
					}
					if index < 0 { return error('unknown_client') }
				}
				name := input['name'].trim_space()
				if name == '' || name.len > 96 || name.bytes().any(it < 32) || (op == 'issue' && a.clients.len >= 512) {
					return error('invalid_client')
				}
				for i, c in a.clients {
					if i != index && c.revoked == 0 && c.name.to_lower() == name.to_lower() {
						return error('client_exists')
					}
				}
				if op == 'rename' {
					old := a.clients[index]
					a.clients[index] = Grant{ ...old, name: name }
				} else {
					a.clients << Grant{ id: new_id, name: name, digest: sha256.hexhash(token), issued: now }
				}
			}
			'revoke', 'rotate', 'delete_grant' {
				mut index := -1
				for i, c in a.clients {
					if c.id == input['id'] {
						index = i
						break
					}
				}
				if index < 0 { return error('unknown_client') }
				old := a.clients[index]
				if op == 'delete_grant' {
					if old.revoked == 0 { return error('unknown_client') }
					a.clients.delete(index)
				} else {
					if old.revoked != 0 { return error('unknown_client') }
					a.clients[index] = if op == 'revoke' {
						Grant{ ...old, revoked: now, digest: '' }
					} else {
						Grant{ ...old, issued: now, digest: sha256.hexhash(token) }
					}
				}
			}
			'settings' {
				if input.len == 0 { return error('invalid_settings') }
				for k, v in input {
					if k !in ['contacts', 'mail_address', 'mail_password', 'mail_smtp_host',
						'mail_smtp_port', 'mail_smtp_tls', 'mail_imap_host', 'mail_imap_port',
						'mail_imap_tls'] || v.len > 8192 || v.contains('\x00') {
						return error('invalid_settings')
					}
				}
				if 'contacts' in input {
					if input.len != 1 { return error('invalid_settings') }
					a.settings['contacts'] = input['contacts']
				} else {
					for key in ['mail_address', 'mail_smtp_host', 'mail_smtp_port', 'mail_smtp_tls',
						'mail_imap_host', 'mail_imap_port', 'mail_imap_tls'] {
						if input[key] == '' { return error('invalid_settings') }
						if input['mail_password'] == '' && input[key] != a.settings[key] {
							return error('password_required')
						}
					}
					if input['mail_password'] == '' && a.settings['mail_password'] == '' {
						return error('password_required')
					}
					for k, v in input { if v != '' { a.settings[k] = v } }
				}
			}
			else { return error('invalid_action') }
		}
		return s.encode_managed(a)!
	})!
	return if token != '' {
		json.encode({
			'token': token
			'id':    if op == 'issue' { new_id } else { input['id'] }
		})
	} else {
		'{"ok":true}'
	}
}

fn (mut a ManagedState) add_login(token string, now i64) {
 a.logins=a.logins.filter(it.expires>now)
 if a.logins.len>=8 {a.logins.delete(0)}
 a.logins<<Login{digest:sha256.hexhash(token),expires:now+28800}
}
