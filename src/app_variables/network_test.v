module app_variables

import app_meta
import egress
import json2 as json
import os
import net.urllib
import time

fn test_network_exact_suffix_direct_and_default() ! {
	proxy := Profile{
		kind:   'socks5'
		values: {
			'server':   'proxy.example:1080'
			'username': 'user'
			'password': 'a +b:@/?#'
		}
	}
	u := urllib.parse(proxy.proxy_url())!
	auth := u.user or { return error('missing login') }
	assert auth.password == proxy.values['password']
	n := NetworkState{
		profiles: {
			'edge': proxy
		}
	}
	p := n.policy('DOMAIN,login.example.org,DIRECT\nDOMAIN,example.org,DIRECT\nDOMAIN-SUFFIX,example.org,edge\nDOMAIN-SUFFIX,org,DIRECT\nMATCH,edge')!
	assert egress.decide(p.rules, 'LOGIN.EXAMPLE.ORG.', 443).outbound == 'DIRECT'
	assert egress.decide(p.rules, 'a.b.example.org', 443).outbound == 'edge'
	assert egress.decide(p.rules, 'example.org', 443).outbound == 'DIRECT'
	assert egress.decide(p.rules, 'badexample.org', 443).outbound == 'DIRECT'
	assert egress.decide(p.rules, 'www.example.net', 443).outbound == 'edge'
	for raw in ['MATCH,absent', 'api.example.org=direct', 'DOMAIN,*,edge'] {
		if _ := n.policy(raw) {
			assert false, raw
		}
	}
}

fn test_network_private_and_scoped() ! {
	$if !managed_vault ? {
		return
	}
	root := os.join_path(os.temp_dir(), 'network-' + app_meta.new_id()!)
	defer { os.rmdir_all(root) or {} }
	os.mkdir_all(root)!
	old_config := os.getenv('XDG_CONFIG_HOME')
	os.setenv('XDG_CONFIG_HOME', os.join_path(root, 'test-config'), true)
	defer {
		if old_config == '' {
			os.unsetenv('XDG_CONFIG_HOME')
		} else {
			os.setenv('XDG_CONFIG_HOME', old_config, true)
		}
	}
	path := root + '/vhttpd.toml'
	os.write_file(path, '[engines.site]\nkind="vjsx"\nentry="main.mts"\n')!
	meta := app_meta.initialize(root, 'site', 'component.toml')!
	store := for_engine(path, 'site')!
	os.mkdir_all(store.environment)!
	key_dir := store.network_key_dir()!
	assert !os.exists(key_dir)
	assert private_path(key_dir + '/keys/master.json')

	profile := Profile{
		kind:   'http'
		name:   'office'
		values: {
			'server':   'proxy.lan:8080'
			'username': 'test'
			'password': 'never_print_me'
		}
	}
	create := Change{ action: 'profile_network_create', name: 'office', profile: profile }
	first := apply_for_engine(path, 'site', Request{ app_id: meta.id, change: create })!
	assert !json.encode(first).contains('never_print_me')
	assert !os.read_file(root + '/.runtime/network/store/exits.json')!.contains('never_print_me')
	change := Change{ action: 'profile_network_save', value: 'DOMAIN,api.example.org,office', expected: first.catalog.network_revision }
	view := store.edit_network(change)!
	if _ := store.edit_network(change) {
		assert false
	}
	assert egress.decide(store.network_policy()!.rules, 'api.example.org', 443).outbound == 'office'
	assert Store{ ...store, key: 'other' }.network_policy()!.rules.len == 0
	if _ := store.credentials('office') {
		assert false
	}
	remove := Change{ action: 'profile_network_delete', name: 'office', expected: view.catalog.network_revision }
	if _ := store.edit_network(remove) {
		assert false
	}
	rotated := store.edit_network(Change{
		...create
		action:   'profile_network_rotate'
		expected: remove.expected
		profile:  Profile{
			...profile
			values: {
				'server': 'new.example:9443'
			}
		}
	})!
	assert store.network_policy()!.profiles['office'].values['server'] == 'new.example:9443'
	assert rotated.catalog.usage['office'].len == 1
	standby := store.edit_network(Change{
		...create
		name:     'spare'
		profile:  Profile{ ...profile, name: 'spare' }
		expected: rotated.catalog.network_revision
	})!
	monitored := store.edit_network(Change{
		...change
		expected: standby.catalog.network_revision
		health:   egress.HealthCheck{
			primary: 'office'
			backup:  'spare'
			url:     'https://api.example.org/check'
		}
	})!
	revision := monitored.catalog.network_revision
	assert monitored.catalog.health_report.stale
	assert monitored.catalog.usage['spare'].len == 1
	if _ := store.edit_network(Change{ ...remove, name: 'spare', expected: revision }) {
		assert false, 'An active standby cannot be deleted'
	}
	now := time.now().unix()
	report := egress.HealthReport{
		active:  'office'
		primary: egress.Endpoint{ last: now }
		backup:  egress.Endpoint{ last: now }
	}
	store.publish_health(revision, report)!
	assert !store.read_health(revision, monitored.catalog.health)!.stale
	store.publish_health(revision, egress.HealthReport{ ...report, backup: egress.Endpoint{} })!
	assert store.read_health(revision, monitored.catalog.health)!.stale
	if _ := store.read_health(standby.catalog.network_revision, monitored.catalog.health) {
		assert false, 'Reports from another revision must not be used'
	}
	clear := store.edit_network(Change{ ...change, expected: revision, value: '' })!
	store.edit_network(Change{ ...remove, expected: clear.catalog.network_revision })!
	ciphertext := root + '/.runtime/network/store/exits.json'
	os.write_file(ciphertext, 'invalid')!
	if _ := store.network_policy() {
		assert false, 'Corrupt policy must fail closed'
	}
}

fn test_network_private_files() {
	assert private_path('/sample/.runtime/network/keys/master.json')
	assert private_path('/sample/.runtime/network/store/exits.json')
	assert !private_path('/sample/public/network/index.html')
}
