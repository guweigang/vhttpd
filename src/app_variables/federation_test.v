module app_variables

import app_meta
import crypto.sha256
import json2 as json
import os
import rand

fn test_federated_sessions() ! {
	$if managed_vault ? {
		root := os.join_path(os.real_path(os.temp_dir()), rand.uuid_v4())
		os.mkdir_all(os.join_path(root, 'invites'))!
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
			key:          'one'
			declarations: {
				'mcp_managed_access':      app_meta.Variable{}
				'managed_workspaces':      app_meta.Variable{}
				'managed_federation':      app_meta.Variable{}
				'managed_identity_issuer': app_meta.Variable{}
			}
		}
		t := json.decode[map[string]string](s.access('identity_create', '', {})!)!['token']
		pair_auth:='Bearer '+t
        secret:='f'.repeat(64)
        pair_key:=sha256.hexhash(secret)
        data:={'challenge':pair_key,'audience':'demo','expected':s.pk_owner(pair_auth)!.workspace}
        pair:=json.decode[map[string]string](s.access('identity_pair_create','',data)!)!
        assert pair['pin'].len==8
        if _:=s.access('identity_pair_approve','',data){assert false}
        s.access('identity_pair_approve',pair_auth,data)!
        if _:=s.access('identity_pair_approve',pair_auth,data){assert false}
        if _:=s.access('identity_pair_claim','',{'verifier':pair_key}){assert false}
        got:=json.decode[map[string]string](s.access('identity_pair_claim','',{'verifier':secret})!)!
        assert s.pk_owner('Bearer '+got['token'])!.workspace==data['expected']
        if _:=s.access('identity_pair_claim','',{'verifier':secret}){assert false}
        assert json.decode[map[string]string](s.access('identity_recovery',pair_auth,{})!)!['recovery'].len==73
        b := json.decode[map[string]string](s.access('identity_create', '', {})!)!['token']
		proof := {
			'proof': 'a'.repeat(64)
		}
		if _ := s.access('identity_bind', '', proof) {
			assert false
		}
		s.access('identity_bind', 'Bearer ' + t, proof)!
		if _ := s.access('identity_bind', 'Bearer ' + b, proof) {
			assert false
		}
		if _ := s.access('identity_login', '', {
			'proof': 'b'.repeat(64)
		}) {
			assert false
		}
		a := json.decode[map[string]string](s.access('identity_login', '', proof)!)!['token']
		s.access('identity_verify', 'Bearer ' + a, proof)!
		if _ := s.access('identity_verify', 'Bearer ' + b, proof) {
			assert false
		}
		assert a != t && a[..27] == t[..27] && s.principal('Bearer ' + a) == 'owner'
		scoped := Store{
			root:         s.root
			key:          'mail'
			declarations: {
				'mcp_managed_access':      app_meta.Variable{}
				'managed_workspaces':      app_meta.Variable{}
				'managed_federation':      app_meta.Variable{}
				'managed_single_identity': app_meta.Variable{}
			}
		}
		mut auth := []string{}
		mut keys := []string{}
		for ch in ['a', 'b'] {
			id := ch.repeat(24)
			invite := ch.repeat(64)
			os.write_file(os.join_path(root, 'invites', id), sha256.hexhash(invite))!
			key_value := 'ws_' + id + '_' + 'f'.repeat(64)
			keys << key_value
			scoped.access('claim', 'Bearer ' + key_value, {
				'invite': invite
			})!
			auth << 'Bearer ' + json.decode[map[string]string](scoped.access('login', 'Bearer ' + key_value, {})!)!['token']
		}
		one := {
			'proof':   'c'.repeat(64)
			'account': '1'.repeat(24)
		}
		two := {
			'proof':   'd'.repeat(64)
			'account': '2'.repeat(24)
		}
		scoped.access('identity_bind', auth[0], one)!
		assert scoped.access('identity_info', auth[0], {})!.contains(one['account'])
		if _ := scoped.access('identity_info', '', {}) {
			assert false
		}
		if _ := scoped.access('identity_bind', auth[1], one) {
			assert false
		}
		if _ := scoped.access('identity_bind', auth[0], two) {
			assert false
		}
		if _ := scoped.access('identity_unbind', auth[0], {
			'account':  one['account']
			'recovery': keys[1]
		}) {
			assert false
		}
		old_login := json.decode[map[string]string](scoped.access('identity_login', '', one)!)!['token']
		scoped.access('identity_unbind', auth[0], {
			'account':  one['account']
			'recovery': keys[0]
		})!
		assert scoped.principal('Bearer ' + old_login) == ''
		assert scoped.principal(auth[0]) == 'owner'
		if _ := scoped.access('identity_login', '', one) {
			assert false
		}
		scoped.access('identity_bind', auth[0], two)!
		scoped.access('identity_bind', auth[1], one)!
		if _ := scoped.access('identity_unbind', auth[0], {
			'account':  one['account']
			'recovery': keys[0]
		}) {
			assert false
		}
		assert scoped.access('identity_info', auth[0], {})!.contains(two['account'])
	}
}
