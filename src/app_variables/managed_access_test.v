module app_variables

import app_meta
import os
import rand
import json2 as json

fn test_managed_access_is_scoped_atomic_and_revocable() ! {
	root := os.join_path(os.real_path(os.temp_dir()), rand.uuid_v4(), 'private', 'vars')
	defer { os.rmdir_all(root) or {} }
	s := Store{
		root:         root
		key:          'first'
		declarations: {
			'mcp_managed_access': app_meta.Variable{}
		}
	}
	other := Store{ ...s, key: 'second' }
	owner := 'Bearer ' + 'f'.repeat(64)
	s.access('claim', owner, {})!
	if _ := s.access('claim', owner, {}) {
		assert false
	}
	assert s.principal(owner) == 'owner'
	assert other.principal(owner) == ''
	client := json.decode[map[string]string](s.access('issue', owner, {
		'name': 'desktop'
	})!)!
	auth := 'Bearer ' + client['token']
	assert s.principal(auth) == client['id']
	assert !s.access('view', owner, {})!.contains(client['token'])
	if _ := s.access('issue', auth, {
		'name': 'nested'
	}) {
		assert false
	}
	mut mail := {
		'mail_password':  'secret-value'
		'mail_address':   'me@example.invalid'
		'mail_smtp_host': 'smtp.example.invalid'
		'mail_smtp_port': '465'
		'mail_smtp_tls':  'ssl'
		'mail_imap_host': 'imap.example.invalid'
		'mail_imap_port': '993'
		'mail_imap_tls':  'ssl'
	}
	s.access('settings', owner, mail)!
	mail['mail_password'] = ''
	mail['mail_smtp_host'] = 'new.example.invalid'
	if _ := s.access('settings', owner, mail) {
		assert false
	}
	assert s.managed_mail()!['smtp_host'] == 'smtp.example.invalid'
	assert !s.access('view', owner, {})!.contains('secret-value')
	assert !s.access('view', auth, {})!.contains('secret-value')
	s.access('issue', owner, {'name': 'other'})!
	change := {'id': client['id'], 'name': '  Mac 助手  '}
	if _ := s.access('rename', auth, change) { assert false }
	for name in ['   ', 'OTHER', 'a\nb', 'a'.repeat(97)] {
		if _ := s.access('rename', owner, {'id': client['id'], 'name': name}) { assert false }
	}
	before := s.managed_state()!.clients[0]
	assert s.access('rename', owner, change)! == '{"ok":true}'
	after := s.managed_state()!.clients[0]
	assert after == Grant{ ...before, name: 'Mac 助手' }
	assert s.principal(auth) == client['id']
	rotated := json.decode[map[string]string](s.access('rotate', owner, {
		'id': client['id']
	})!)!
	assert s.principal(auth) == ''
	assert s.principal('Bearer ' + rotated['token']) == client['id']
	target := {'id': client['id']}
	if _ := s.access('delete_grant', owner, target) { assert false }
	assert s.principal('Bearer ' + rotated['token']) == client['id']
	s.access('revoke', owner, {
		'id': client['id']
	})!
	if _ := s.access('rename', owner, change) { assert false }
	reissued := json.decode[map[string]string](s.access('issue', owner, {'name': 'Mac 助手'})!)!
	active := 'Bearer ' + reissued['token']
	if _ := s.access('delete_grant', active, target) { assert false }
	assert s.access('delete_grant', owner, target)! == '{"ok":true}'
	if _ := s.access('delete_grant', owner, target) { assert false }
	assert !s.access('view', owner, {})!.contains(client['id'])
	assert s.managed_state()!.clients.len == 2
	assert s.principal(active) == reissued['id']
	assert s.principal('Bearer ' + rotated['token']) == ''
	assert s.principal(owner) == 'owner'
}
