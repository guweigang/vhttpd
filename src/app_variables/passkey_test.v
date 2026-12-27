module app_variables

import app_meta
import json2 as json
import os
import rand

fn test_passkey_challenges_and_legacy_recovery() ! {
	$if passkeys ? {
		root := os.join_path(os.real_path(os.temp_dir()), rand.uuid_v4())
		defer { os.rmdir_all(root) or {} }
		s := Store{
			root:         os.join_path(root, 'state', 'vars')
			key:          'local'
			declarations: {
				'mcp_managed_access': app_meta.Variable{}
				'managed_passkeys':   app_meta.Variable{ default_value: 'true' }
			}
		}
		owner := 'Bearer ' + 'c'.repeat(64)
		s.access('claim', owner, {})!
		if _ := s.access('login', '', {}) {
			assert false
		}
		login := json.decode[map[string]string](s.access('login', owner, {})!)!
		auth := 'Bearer ' + login['token']
		assert s.principal(auth) == 'owner'
		origin := 'http://localhost:19886'
		if _ := s.access('passkey_begin', '', {
			'origin': 'http://outside.invalid:19886'
		}) {
			assert false
		}
		opts := json.decode[map[string]string](s.access('passkey_begin', '', {
			'origin': origin
		})!)!
		nonce := opts['challenge']
		assert nonce.len == 43
		if _ := s.challenge(nonce, origin, 'other', false) {
			assert false
		}
		s.challenge(nonce, origin, 'get', false)!
		if _ := s.challenge(nonce, origin, 'get', false) {
			assert false
		}
		client := json.decode[map[string]string](s.access('issue', auth, {
			'name': 'orca'
		})!)!
		agent := 'Bearer ' + client['token']
		for op in ['passkey_list', 'passkey_enroll', 'passkey_remove'] {
			if _ := s.access(op, agent, {
				'origin': origin
			}) {
				assert false
			}
		}
		s.access('logout', auth, {})!
		assert s.principal(auth) == ''
		assert s.principal(agent) == client['id']
		assert s.principal(owner) == 'owner'
	}
}
