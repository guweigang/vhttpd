module app_variables

import json2 as json
import time
import crypto.sha256

// Narrow capability surface. Do not expose settings, client tokens or workspace
// administration through auth. Both APIs share the same installation and vault.
pub fn (s Store) auth_call(op string, token string, input map[string]string) !string {
	s.managed_check()!
	auth := if token == '' { '' } else { 'Bearer ' + token }
	match op {
		'current', 'recent' {
			if !token.starts_with('ss_') { return error('unauthorized') }
			scoped := s.pk_owner(auth)!
			if op == 'current' {
				return json.encode({
					'workspace_id': scoped.workspace
				})
			}
			now := time.now().unix()
			for item in scoped.managed_state()!.logins {
				if item.digest == sha256.hexhash(token) && item.expires > now && item.recent_until() > now {
					return json.encode({
						'verified_until': item.recent_until()
					})
				}
			}
			return error('reauth_required')
		}
		'logout' {
			if !token.starts_with('ss_') { return error('unauthorized') }
			return s.access(op, auth, input)
		}
		'identity_create', 'identity_login', 'identity_verify', 'identity_bind', 'identity_recovery',
		'identity_devices', 'identity_revoke', 'identity_pair_create', 'identity_pair_status',
		'identity_pair_approve', 'identity_pair_reject', 'identity_pair_cancel',
		'identity_pair_claim' {
			return s.federated_access(op, auth, input)
		}
		'passkey_begin', 'passkey_login', 'passkey_enroll', 'passkey_register', 'passkey_list',
		'passkey_remove', 'passkey_verify_begin', 'passkey_verify_finish', 'passkey_recover_begin',
		'passkey_recover_finish' {
			return s.pk_access(op, auth, input)
		}
		else { return error('invalid_action') }
	}
}
