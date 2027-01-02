module app_variables

import app_meta
import json2 as json
import os
import rand

fn test_auth_denies_undeclared_access() {
	s := Store{}
	if _ := s.auth_call('identity_create', '', {}) {
		assert false
	}
}

fn test_auth_shares_existing_sessions_without_workspace_admin() ! {
	$if managed_vault ? {
		root := os.join_path(os.real_path(os.temp_dir()), rand.uuid_v4())
		os.mkdir_all(root)!
		prev := os.getenv('VHTTPD_WORKSPACE_DIR')
		os.setenv('VHTTPD_WORKSPACE_DIR', root, true)
		defer {
			os.setenv('VHTTPD_WORKSPACE_DIR', prev, true)
			os.rmdir_all(root) or {}
		}
		key := os.join_path(root, 'master.key')
		os.write_file(key, 'c'.repeat(64))!
		os.chmod(key, 0o600)!
		s := Store{
			root:         os.join_path(root, 'private', 'vars')
			key:          'demo'
			declarations: {
				'mcp_managed_access':      app_meta.Variable{}
				'managed_workspaces':      app_meta.Variable{}
				'managed_federation':      app_meta.Variable{}
				'managed_identity_issuer': app_meta.Variable{}
			}
		}
		token := json.decode[map[string]string](s.access('identity_create', '', {})!)!['token']
		bearer := 'Bearer ' + token
		id := s.pk_owner(bearer)!.workspace
		assert json.decode[map[string]string](s.auth_call('current', token, {})!)!['workspace_id'] == id
		s.auth_call('recent', token, {})!
		for op in ['settings', 'issue', 'view', 'claim'] {
			if _ := s.auth_call(op, token, {}) {
				assert false
			}
		}
		other := Store{ ...s, key: 'other' }
		if _ := other.auth_call('current', token, {}) {
			assert false
		}
		proof := {
			'proof': 'e'.repeat(64)
		}
		s.access('identity_bind', bearer, proof)!
		other_token := json.decode[map[string]string](s.auth_call('identity_login', '', proof)!)!['token']
		assert s.pk_owner('Bearer ' + other_token)!.workspace == id
		s.auth_call('logout', token, {})!
		assert s.principal(bearer) == ''
		if _ := s.auth_call('recent', token, {}) {
			assert false
		}
		s.auth_call('current', other_token, {})!
	}
}
