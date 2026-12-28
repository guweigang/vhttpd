module app_variables

import admin_state_store
import app_meta
import app_bundle
import crypto.rand
import crypto.sha256
import encoding.hex
import json2 as json
import net.urllib
import egress
import os
import time

// This catalog is not part of manifest credentials: applications can never
// bind an egress password to a VJSX credential alias.
struct NetworkState {
mut:
	profiles map[string]Profile
	routes   map[string]string
	checks   map[string]egress.HealthCheck
}

pub struct NetworkPolicy {
pub:
	health   egress.HealthCheck
	rules    []egress.Rule
	profiles map[string]Profile
}

fn network_templates() map[string]app_meta.CredentialTemplate {
	server := app_meta.CredentialField{ label: '服务器 host:port', required: true, secret: false }
	password := app_meta.CredentialField{ label: '密码' }
	proxy := {
		'server':   server
		'username': app_meta.CredentialField{ label: '用户名', secret: false }
		'password': password
	}
	mut templates := {
		'http':   app_meta.CredentialTemplate{ name: 'HTTP', fields: proxy }
		'socks5': app_meta.CredentialTemplate{ name: 'SOCKS5', fields: proxy.clone() }
	}
	$if vhttpd_hy2 ? {
		templates['hy2'] = app_meta.CredentialTemplate{
			name:   'Hysteria 2'
			fields: {
				'server':   server
				'sni':      app_meta.CredentialField{ label: 'TLS 服务器名称 (SNI)', required: true, secret: false }
				'password': app_meta.CredentialField{ ...password, required: true }
			}
		}
	}
	return templates
}

fn check_exit(p Profile) ! {
	t := network_templates()[p.kind] or { return error('network_unsupported') }
	validate_profile(p, p.kind, t)!
	v := p.values
	server := v['server']
	port := server.all_after_last(':')
	if server.count(':') != 1 || !egress.valid_domain(server.all_before(':')) || port.int() !in 1 .. 65536
		|| port.int().str() != port {
		return error('network_invalid_server')
	}
	if p.kind == 'hy2' {
		if !egress.valid_domain(v['sni']) || v['password'].len > 1024 {
			return error('network_invalid_server')
		}
	} else if ('username' in v) != ('password' in v) || v['username'].contains(':')
		|| v['username'].len > 255 || v['password'].len > 255 {
		return error('network_invalid_login')
	}
}

fn (n NetworkState) policy(raw string) !NetworkPolicy {
	return n.checked_policy(raw, egress.HealthCheck{})
}

fn (n NetworkState) checked_policy(raw string, health egress.HealthCheck) !NetworkPolicy {
	rules := egress.compile(raw)!
	health.validate(rules)!
	mut profiles := map[string]Profile{}
	for rule in rules {
		id := rule.outbound
		if id in ['DIRECT', 'REJECT'] || id in profiles { continue }
		p := n.profiles[id] or { return error('network_unknown_exit') }
		check_exit(p)!
		profiles[id] = p
	}
	if health.backup != '' {
		p := n.profiles[health.backup] or { return error('network_unknown_exit') }
		check_exit(p)!
		profiles[health.backup] = p
	}
	return NetworkPolicy{ rules: rules, profiles: profiles, health: health }
}

pub fn (p Profile) proxy_url() string {
	user := if p.values['username'] == '' {
		''
	} else {
		urllib.query_escape(p.values['username']).replace('+', '%20') + ':' + urllib.query_escape(p.values['password']).replace('+', '%20') + '@'
	}
	return p.kind + '://' + user + p.values['server']
}

fn (s Store) network_id() string {
	return os.file_name(s.root) + '/' + s.key
}

fn (s Store) network_path() !string {
	root := os.join_path(s.environment, 'network')
	if os.is_link(s.environment) || os.is_link(root) { return error('network_unsafe') }
	for part in ['store/exits'] {
		path := os.join_path(root, part + '.json')
		if os.is_link(os.dir(path)) || os.is_link(path) { return error('network_unsafe') }
		if os.exists(path) {
			st := os.stat(path)!
			if st.get_filetype() != .regular || st.mode & 0o077 != 0 {
				return error('network_unsafe')
			}
		}
	}
	return root
}

// A backup of the instance contains ciphertext only. The service and
// Workbench helper must run under the same OS account.
fn (s Store) network_key_dir() !string {
	base := os.user_config_dir()!
	if !os.is_abs_path(base) { return error('network_unsafe') }
	return os.join_path(base, 'vhttpd-workbench', app_bundle.private_variables_dir, sha256.hexhash(os.real_path(s.environment)))
}

fn (s Store) network_key(create bool) ![]u8 {
	root := s.network_key_dir()!
	path := os.join_path(root, 'keys', 'master.json')
	for part in [os.dir(root), root, os.dir(path), path] {
		if os.is_link(part) { return error('network_unsafe') }
	}
	if os.exists(path) {
		st := os.stat(path)!
		if st.get_filetype() != .regular || st.mode & 0o077 != 0 { return error('network_unsafe') }
	} else if !create {
		return error('network_key_unavailable')
	}
	mut files := admin_state_store.FileStore.new(root)!
	$if !windows {
		os.chmod(root, 0o700)!
	}

	if create {
		files.update('keys', 'master', fn (raw string) !string {
			if raw != '' { return raw }
			return rand.bytes(32)!.hex()
		})!
	}
	key := files.get('keys', 'master')!.value
	if key.len != 64 { return error('network_unsafe') }
	return hex.decode(key)
}

const network_scope = 'workbench/network/v1'

fn network_decode(raw string, key []u8) !NetworkState {
	if raw == '' { return error('network_invalid_store') }
	return json.decode[NetworkState](vault_open_key(raw, network_scope, key)!) or { return error('network_invalid_store') }
}

fn (s Store) load_network() !(NetworkState, string) {
	if s.environment == '' { return NetworkState{}, '' }
	root := s.network_path()!
	if !os.exists(os.join_path(root, 'store', 'exits.json')) { return NetworkState{}, '' }
	mut files := admin_state_store.FileStore.new(root)!
	key := s.network_key(false)!
	raw := files.get('store', 'exits')!.value
	return network_decode(raw, key)!, sha256.hexhash(raw)
}

// Called by the executor refresh thread only. Workbench writes by atomic
// replacement. Hash the ciphertext so rapid same-size edits are detected.
pub fn (s Store) network_update(previous string) !(string, NetworkPolicy) {
	if s.key == '' || s.environment == '' { return '', NetworkPolicy{} }
	root := s.network_path()!
	path := os.join_path(root, 'store', 'exits.json')
	if !os.exists(path) {
		if previous != '' { return error('network_missing') }
		return '', NetworkPolicy{}
	}
	raw := os.read_file(path)!
	revision := sha256.hexhash(raw)
	if revision == previous { return revision, NetworkPolicy{} }
	n := network_decode(raw, s.network_key(false)!)!
	return revision, n.checked_policy(n.routes[s.network_id()], n.checks[s.network_id()])!
}

pub fn (s Store) network_policy() !NetworkPolicy {
	if s.key == '' { return NetworkPolicy{} }
	n, _ := s.load_network()!
	return n.checked_policy(n.routes[s.network_id()], n.checks[s.network_id()])
}

fn (s Store) edit_network(c Change) !View {
	$if !managed_vault ? {
		return error('network_unsupported')
	}
	app := s.network_id()
	if c.action != 'profile_network_list' {
		root := s.network_path()!
		mut files := admin_state_store.FileStore.new(root)!
		key := s.network_key(!os.exists(os.join_path(root, 'store', 'exits.json')))!
		files.update('store', 'exits', fn [app, c, key] (raw string) !string {
			if c.expected != if raw == '' { '' } else { sha256.hexhash(raw) } {
				return error('network_changed')
			}
			mut state := if raw == '' { NetworkState{} } else { network_decode(raw, key)! }
			id := c.name
			if c.action == 'profile_network_save' {
				state.checked_policy(c.value, c.health)!
				if c.health.primary == '' {
					state.checks.delete(app)
				} else {
					state.checks[app] = c.health
				}
				if c.value == '' { state.routes.delete(app) } else { state.routes[app] = c.value }
			} else {
				if !app_meta.valid_profile_id(id) || id == 'direct' {
					return error('credential_invalid_id')
				}
				match c.action {
					'profile_network_create', 'profile_network_rotate' {
						if c.action.ends_with('_create') && id in state.profiles {
							return error('credential_already_exists')
						}
						if c.action.ends_with('_rotate') && state.profiles[id].kind != c.profile.kind {
							return error('credential_type_mismatch')
						}
						check_exit(c.profile)!
						state.profiles[id] = c.profile
					}
					'profile_network_delete' {
						for target, rules in state.routes {
							if id in state.checked_policy(rules, state.checks[target])!.profiles {
								return error('credential_in_use')
							}
						}
						state.profiles.delete(id)
					}
					else { return error('credential_invalid_action') }
				}
			}
			return vault_seal_key(json.encode(state, escape_unicode: true), network_scope, key)
		})!
	}
	n, revision := s.load_network()!
	mut profiles := []ProfileInfo{}
	mut usage := map[string][]string{}
	for target, rules in n.routes {
		for id, _ in n.checked_policy(rules, n.checks[target])!.profiles {
			usage[id] << if target == app { '当前应用' } else { target.all_after('/') }
		}
	}
	for id, p in n.profiles { profiles << ProfileInfo{ id: id, name: p.name, kind: p.kind } }
	profiles.sort(a.id < b.id)
	health := n.checks[app]
	report := s.read_health(revision, health) or { egress.HealthReport{ stale: true } }
	return View{ catalog: Catalog{ health_supported: true, health: health, health_report: report, profiles: profiles, templates: network_templates(), usage: usage, network_rules: n.routes[app], network_revision: revision } }
}

// The report never contains target URLs, credentials or response bodies.
struct NetworkSample {
	revision string
	report   egress.HealthReport
}

pub fn (s Store) publish_health(revision string, report egress.HealthReport) ! {
	root := s.network_path()!
	if os.is_link(os.join_path(root, 'health')) { return error('network_unsafe') }
	mut files := admin_state_store.FileStore.new(root)!
	files.put('health', sha256.hexhash(s.network_id()), json.encode(NetworkSample{ revision: revision, report: report }))!
}

fn (s Store) read_health(revision string, c egress.HealthCheck) !egress.HealthReport {
	if c.primary == '' { return egress.HealthReport{} }
	mut files := admin_state_store.FileStore.new(s.network_path()!)!
	entry := files.get('health', sha256.hexhash(s.network_id()))!
	record := json.decode[NetworkSample](entry.value)!
	if record.revision != revision { return error('network_changed') }
	mut report := record.report
	now := time.now().unix()
	limit := c.interval_s * 2 + c.timeout_s
	report.stale = now - report.primary.last > limit || (c.backup != '' && now - report.backup.last > limit)
	return report
}
