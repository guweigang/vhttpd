module app_variables

import admin_state_store
import app_meta
import egress
import app_bundle
import json2 as json
import os

pub struct Profile {
pub:
	kind   string @[json: 'type']
	name   string
	values map[string]string
}

pub struct ProfileInfo {
pub:
	id   string
	name string
	kind string
}

pub struct Catalog {
pub:
	health egress.HealthCheck
	health_report egress.HealthReport
	health_supported bool
	network_rules string
	network_revision string
	usage map[string][]string
	templates    map[string]app_meta.CredentialTemplate
	requirements map[string]app_meta.CredentialRequirement
	profiles     []ProfileInfo
	bindings     map[string]string
}

struct Binding {
	profile    string
	kind       string
	deployment string
}

fn environment_store(path string) !Store {
	if path == '' { return error('credential_environment_missing') }
	return Store{ environment: os.join_path(os.dir(os.abs_path(path)), '.runtime') }
}

pub fn for_acme(path string, provider string, id string) !Store {
	schema := app_meta.dns_providers()!
	template := schema[provider] or { return error('unknown_dns_provider') }
	if !app_meta.valid_profile_id(id) { return error('invalid_dns_credentials') }
	env := environment_store(path)!
	return Store{ ...env, builtin_type: template.kind, builtin_id: id }
}

fn (s Store) directory(create bool) !string {
	if s.environment == '' || os.is_link(s.environment) {
		return error('credential_unsafe_directory')
	}
	dir := os.join_path(s.environment, 'credentials')
	for path in [s.environment, dir] {
		if os.is_link(path) { return error('credential_unsafe_directory') }
		if create && !os.exists(path) { os.mkdir(path, mode: 0o700)! }
		if os.exists(path) && !os.is_dir(path) { return error('credential_unsafe_directory') }
	}
	$if !windows {
		if os.exists(dir) && os.stat(dir)!.mode & 0o077 != 0 {
			return error('credential_directory_not_private')
		}
	}
	return dir
}

fn decode_profile(raw string) !Profile {
	if raw.len > 65536 { return error('credential_size_limit') }
	data := json.decode[map[string]json.Any](raw) or { return error('credential_invalid_json') }
	if ('name' in data && data['name']! !is string) || data['type']! !is string || data['values']! !is map[string]json.Any || data.keys().any(it !in [
		'type',
		'name',
		'values',
	]) {
		return error('credential_invalid_json')
	}
	for _, v in data['values']!.as_map() {
		if v !is string { return error('credential_invalid_value') }
	}
	return json.decode[Profile](raw) or { return error('credential_invalid_json') }
}

fn (s Store) profile(id string) !Profile {
	if !app_meta.valid_profile_id(id) { return error('credential_invalid_id') }
	dir := s.directory(false)!
	file := os.join_path(dir, id + '.json')
	if os.is_link(file) || !os.is_file(file) || os.file_size(file) > 65536 {
		return error('credential_unavailable')
	}
	$if !windows {
		if os.stat(file)!.mode & 0o077 != 0 { return error('credential_file_not_private') }
	}
	return decode_profile(os.read_file(file)!)
}

fn validate_profile(p Profile, kind string, t app_meta.CredentialTemplate) ! {
	if p.kind != kind || p.name.len > 128 || p.name.bytes().any(it < 32) || p.values.len == 0 {
		return error('credential_type_mismatch')
	}
	for k, v in p.values {
		if k !in t.fields || v.len > 8192 || v.trim_space() == '' || v.contains_any('\r\n\x00') {
			return error('credential_invalid_value')
		}
	}
	for k, f in t.fields {
		if f.required && k !in p.values { return error('credential_field_required') }
	}
}

fn (s Store) checked(id string, kind string) !Profile {
	templates := s.manifest.templates()!
	t := templates[kind] or { return error('credential_unknown_type') }
	p := s.profile(id)!
	validate_profile(p, kind, t)!
	return p
}

// Resolve only declared aliases. Read the profile once per call so rotations cannot mix generations.
pub fn (s Store) credentials(alias string) !map[string]string {
	if s.builtin_id != '' {
		if alias != 'dns' { return error('credential_undeclared') }
		return s.checked(s.builtin_id, s.builtin_type)!.values
	}
	req := s.manifest.credentials[alias] or { return error('credential_undeclared') }
	state := s.state()!
	b := state.bindings[alias] or { return error('credential_unbound') }
	if b.kind != req.kind { return error('credential_type_mismatch') }
	return s.checked(b.profile, req.kind)!.values
}

fn (s Store) catalog() !Catalog {
	templates := s.manifest.templates()!
	dir := s.directory(false)!
	mut profiles := []ProfileInfo{}
	if os.exists(dir) {
		mut files := os.ls(dir)!
		files.sort()
		for f in files {
			if !f.ends_with('.json') { continue }
			id := f[..f.len - 5]
			p := s.profile(id) or { continue }
			t := templates[p.kind] or { continue }
			validate_profile(p, p.kind, t) or { continue }
			profiles << ProfileInfo{ id: id, name: p.name, kind: p.kind }
		}
	}
	mut bindings := map[string]string{}
	if s.root != '' {
		for alias, b in s.state()!.bindings {
			if alias in s.manifest.credentials && s.manifest.credentials[alias].kind == b.kind {
				bindings[alias] = b.profile
			}
		}
	}
	return Catalog{ templates: templates, profiles: profiles, requirements: s.manifest.credentials, bindings: bindings }
}

fn (s Store) ensure_unbound(id string) ! {
	root := os.join_path(s.environment, app_bundle.private_variables_dir)
	if os.is_link(root) { return error('application_variables_unsafe_path') }
	if !os.exists(root) { return }
	for config in os.ls(root)! {
		path := os.join_path(root, config)
		apps := os.join_path(path, 'apps')
		if os.is_link(path) || os.is_link(apps) {
			return error('application_variables_unsafe_path')
		}
		if !os.is_dir(apps) { continue }
		for file in os.ls(apps)! {
			if !file.ends_with('.json') { continue }
			entry := os.join_path(apps, file)
			if os.is_link(entry) || !os.is_file(entry) {
				return error('application_variables_unsafe_path')
			}
			state := decode_state(os.read_file(entry)!)!
			for _, binding in state.bindings {
				if binding.profile == id { return error('credential_in_use') }
			}
		}
	}
}

fn (s Store) edit_profiles(c Change) !View {
	id := c.name
	match c.action {
		'profile_list' {}
		'profile_create', 'profile_rotate', 'profile_delete' {
			if !app_meta.valid_profile_id(id) { return error('credential_invalid_id') }
			s.directory(true)!
			mut files := admin_state_store.FileStore.new(s.environment)!
			if c.action == 'profile_delete' {
				s.checked(id, c.profile.kind)!
				s.ensure_unbound(id)!
				files.delete('credentials', id)!
			} else {
				p := c.profile
				templates := s.manifest.templates()!
				template := templates[p.kind] or { return error('credential_unknown_type') }
				validate_profile(p, p.kind, template)!
				files.update('credentials', id, fn [c, p] (raw string) !string {
					if c.action == 'profile_create' {
						if raw != '' { return error('credential_already_exists') }
					} else if decode_profile(raw)!.kind != p.kind {
						return error('credential_type_mismatch')
					}
					encoded := json.encode(p, escape_unicode: true)
					if encoded.len > 65536 { return error('credential_size_limit') }
					return encoded
				})!
			}
		}
		'profile_bind', 'profile_unbind' {
			req := s.manifest.credentials[id] or { return error('credential_undeclared') }
			if c.action == 'profile_bind' { s.checked(c.value, req.kind)! }
			mut files := s.open()!
			files.update('apps', s.key, fn [id, c, req] (raw string) !string {
				mut state := decode_state(raw)!
				if c.action == 'profile_unbind' {
					state.bindings.delete(id)
				} else {
					state.bindings[id] = Binding{ profile: c.value, kind: req.kind }
				}
				return json.encode(state, escape_unicode: true)
			})!
		}
		else { return error('credential_invalid_action') }
	}
	return View{ catalog: s.catalog()! }
}
