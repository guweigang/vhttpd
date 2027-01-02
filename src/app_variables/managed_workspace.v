module app_variables

import crypto.hmac
import crypto.rand
import crypto.sha256
import encoding.hex
import json2 as json
import os
import time

// Hosted installations opt in explicitly. Never fall back to the local owner.
pub fn (s Store) hosted() bool {
	return s.declares('managed_workspaces')
}

fn vault_dir() !string {
	dir := os.getenv('VHTTPD_WORKSPACE_DIR')
	if !os.is_abs_path(dir) || os.is_link(dir) { return error('vault_unavailable') }
	return dir
}

fn master_key() ![]u8 {
	path := os.join_path(vault_dir()!, 'master.key')
	if os.is_link(path) || (os.stat(path)!.mode & 0o077) != 0 { return error('vault_unavailable') }
	raw := os.read_file(path)!.trim_space()
	if raw.len != 64 { return error('vault_unavailable') }
	return hex.decode(raw)!
}

fn (s Store) scope(auth string) !Store {
	if !s.hosted() { return s }
	if auth.len != 99 || !auth.starts_with('Bearer ') || auth[7..10] !in ['ws_', 'ss_', 'am_']
		|| auth[34] != 95 || !auth[10..34].bytes().all(it.is_hex_digit())
		|| !auth[35..].bytes().all(it.is_hex_digit()) {
		return error('unauthorized')
	}
	id := auth[10..34].to_lower()
	return s.for_workspace(id)!
}

pub fn (s Store) authorized_scope(auth string) !Store {
	scoped := s.scope(auth)!
	if scoped.hosted() && scoped.local_principal(auth) == '' { return error('unauthorized') }
	return scoped
}

pub fn (s Store) principal(auth string) string {
	scoped := s.scope(auth) or { return '' }
	return scoped.local_principal(auth)
}

struct Login {
 verified_until i64
 paired bool
	digest  string
	expires i64
}

fn (s Store) verify_invitation(invite string) ! {
	if invite.len != 64 || !invite.starts_with(s.workspace) || !invite.bytes().all(it.is_hex_digit()) {
		return error('invalid_invitation')
	}
	path := os.join_path(vault_dir()!, 'invites', s.workspace)
	expected := os.read_file(path) or { return error('invalid_invitation') }
	if !hmac.equal(expected.trim_space().bytes(), sha256.hexhash(invite).bytes()) {
		return error('invalid_invitation')
	}
}

pub fn (s Store) access(op string, auth string, input map[string]string) !string {
 if op.starts_with("identity_") {return s.federated_access(op,auth,input)!}
 if op.starts_with('passkey_') {return s.pk_access(op,auth,input)!}
	if !s.hosted() {
		if op in ['login', 'logout'] && !s.declares('managed_passkeys') { return error('invalid_action') }
		return s.local_access(op, auth, input)!
	}
	if op == 'status' {
		master_key() or { return error('vault_unavailable') }
		return '{"hosted":true,"initialized":true}'
	}
	if s.declares('managed_job_seconds') {
		if op == 'job_next' { return s.next_job()! }
		if op == 'job_validate' { return s.validate_job(input['id'], input['lease'], input['mailbox'])! }
		if op == 'job_finish' { return s.finish_job(input['id'], input['result'] == 'ok', input['lease'])! }
	}
	scoped := s.scope(auth)!
	if op in ['daily_quota', 'consume', 'subscribe', 'audit', 'report'] {
		return scoped.control(op, auth, input)!
	}
	if op == 'claim' { scoped.verify_invitation(input['invite'])! }
	if op !in ['claim', 'login', 'logout', 'settings', 'rotate', 'revoke', 'issue', 'rename', 'delete_grant'] {
		return scoped.local_access(op, auth, input)!
	}
	result := scoped.local_access(op, auth, input) or {
		if scoped.managed_state()!.owner != '' {
			scoped.audit('anonymous', op, 'denied') or {}
		}
		return err
	}
	// Never fail a completed credential rotation because audit storage failed.
	scoped.audit('owner', op, 'ok') or {}
	return result
}

fn (s Store) decode_managed(raw string) !ManagedState {
	if !s.hosted() { return json.decode[ManagedState](raw)! }
	text := vault_open(raw, s.key) or { return error('vault_unavailable') }
	return json.decode[ManagedState](text)!
}

fn (s Store) encode_managed(a ManagedState) !string {
	raw := json.encode(a, escape_unicode: true)
	if !s.hosted() { return raw }
	return vault_seal(raw, s.key) or { return error('vault_unavailable') }
}

fn (s Store) new_token(op string) !string {
	if op !in ['issue', 'rotate', 'login'] { return '' }
	prefix := if op == 'login' { 'ss_' } else { 'am_' }
	return prefix + (if s.hosted() { s.workspace + '_' } else { '' }) + rand.bytes(32)!.hex()
}

fn (a &ManagedState) login_valid(hash []u8) bool {
	now := time.now().unix()
	return a.logins.any(it.expires > now && hmac.equal(it.digest.bytes(), hash))
}
