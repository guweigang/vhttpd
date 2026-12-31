module app_variables

import app_meta
import crypto.sha256
import json2 as json
import os
import rand

fn test_workspace_scope_and_vault() ! {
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
				'mcp_managed_access':  app_meta.Variable{}
				'managed_workspaces':  app_meta.Variable{}
				'mail_attachments':    app_meta.Variable{}
				'managed_blob_bytes':  app_meta.Variable{ default_value: '6' }
				'managed_daily_limit': app_meta.Variable{ default_value: '1' }
				'managed_job_seconds': app_meta.Variable{ default_value: '60' }
			}
		}
		mut users := []string{}
		for ch in ['a', 'b'] {
			id := ch.repeat(24)
			owner := 'Bearer ws_' + id + '_' + 'd'.repeat(64)
			invite := ch.repeat(64)
			os.write_file(os.join_path(root, 'invites', id), sha256.hexhash(invite))!
			if _ := s.access('claim', owner, {
				'invite': '0'.repeat(64)
			}) {
				assert false
			}
			s.access('claim', owner, {
				'invite': invite
			})!
			if _ := s.access('claim', owner, {
				'invite': invite
			}) {
				assert false
			}
			assert s.principal(owner) == ''
			login := json.decode[map[string]string](s.access('login', owner, {})!)!
			auth := 'Bearer ' + login['token']
			assert s.principal(auth) == 'owner'
			users << auth
		}
		a := s.authorized_scope(users[0])!
		b := s.authorized_scope(users[1])!
		assert a.key != b.key
		sealed := vault_seal('secret', a.key)!
		assert !sealed.contains('secret')
		if _ := vault_open(sealed, b.key) {
			assert false
		}
		digest := a.put_blob('hidden'.bytes())!
		if _ := b.get_blob(digest, 100) {
			assert false
		}
		assert a.put_blob('hidden'.bytes())! == digest
		if _ := a.put_blob('x'.bytes()) {
			assert false
		} else {
			assert err.msg() == 'storage_limit'
		}
		b.put_blob('x'.bytes())!
		initial := json.decode[DailyQuota](s.access('daily_quota', users[0], {})!)!
		assert initial.day > 0
		assert initial.daily_limit == 1
		assert initial.legacy_used == 0
		if _ := s.access('daily_quota', '', {}) {
			assert false
		}
		s.access('consume', users[0], {})!
		assert json.decode[DailyQuota](s.access('daily_quota', users[0], {})!)!.legacy_used == 1
		assert json.decode[DailyQuota](s.access('daily_quota', users[1], {})!)!.legacy_used == 0
		if _ := s.access('consume', users[0], {}) {
			assert false
		} else {
			assert err.msg() == 'daily_limit'
		}
		s.access('consume', users[1], {})!
		report := json.decode[WorkspaceReport](s.access('report', users[0], {})!)!
		assert report.blob_used == 6 && report.daily_used == 1
		assert report.events[0].outcome == 'limit'
		assert s.principal('Job ' + a.workspace) == ''
		if _ := s.read_job_scope(a.workspace) {
			assert false
		}
		s.access('settings', users[0], {
			'mail_address': 'fixture@example.invalid'
			'mail_password': 'fixture'
			'mail_imap_host': 'imap.example.invalid'
			'mail_imap_port': '993'
			'mail_imap_tls': 'tls'
			'mail_smtp_host': 'smtp.example.invalid'
			'mail_smtp_port': '465'
			'mail_smtp_tls': 'tls'
		})!
		s.access('subscribe', users[0], {'enabled': 'true'})!
		job := json.decode[map[string]string](s.next_job()!)!
		assert job['lease'] != ''
		s.validate_job(a.workspace, job['lease'], job['mailbox'])!
		if _ := s.validate_job(a.workspace, job['lease'], 'changed@example.invalid') {
			assert false
		}
		s.access('subscribe', users[0], {'enabled': 'false'})!
		s.access('subscribe', users[0], {'enabled': 'true'})!
		if _ := s.validate_job(a.workspace, job['lease'], job['mailbox']) {
			assert false
		}
		if _ := s.finish_job(a.workspace, true, job['lease']) {
			assert false
		}
		s.access('logout', users[0], {})!
		assert s.principal(users[0]) == ''
		assert s.principal(users[1]) == 'owner'
		os.write_file(key, 'd'.repeat(64))!
		assert s.principal(users[1]) == ''
	}
}
