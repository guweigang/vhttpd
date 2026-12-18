module app_variables

import admin_state_store
import app_bundle
import app_meta
import config
import os
import toml

struct BuiltinSlot {
	kind        string
	option      string
	profile     string
	description string
}

struct BuiltinApplication {
	path  string
	text  string
	entry string
	slots map[string]BuiltinSlot
}

// Resolve the owning engine from the target configuration. The client supplies
// neither a filename nor an option name.
fn builtin_application(path string, text string, engine toml.Any) !BuiltinApplication {
	values := engine.as_map()
	entry := values['entry']!.string()
	if values['kind']!.string() != 'vjsx' { return error('credential_target_missing') }
	if entry != 'builtin:acme' { return error('unknown_builtin_application') }
	mut opts := map[string]string{}
	if options := values['options'] {
		for k, v in options.as_map() { opts[k] = v.string() }
	}
	mut slots := map[string]BuiltinSlot{}
	if opts['challenge'] == 'dns-01' {
		provider := opts['dns_provider']
		spec := app_meta.dns_providers()![provider] or { return error('unknown_dns_provider') }
		slots['dns'] = BuiltinSlot{ kind: spec.kind, option: 'dns_credentials', profile: opts['dns_credentials'], description: 'DNS-01 · ' + provider }
	}
	return BuiltinApplication{ path: path, text: text, entry: entry, slots: slots }
}

fn (s Store) builtin_profiles(path string, id string, entry string, c Change) !View {
	mut target := BuiltinApplication{}
	for source in config.runtime_config_sources(path)! {
		text := os.read_file(source.path)!
		doc := toml.parse_text(text)!
		engine := doc.value('engines').as_map()[id] or { continue }
		if target.path != '' { return error('application_binding_ambiguous') }
		target = builtin_application(source.path, text, engine)!
	}
	if target.entry != entry || app_bundle.engine_identity(path, id)!.app_id != '' {
		return error('application_variables_target_changed')
	}
	if c.action == 'profile_bind' {
		slot := target.slots[c.name] or { return error('credential_target_missing') }
		s.checked(c.value, slot.kind)!
		if slot.profile != c.expected { return error('credential_reference_changed') }
		s.bind_builtin(path, target, id, slot.option, c.value)!
		return s.builtin_profiles(path, id, entry, Change{ action: 'profile_list' })
	}
	if c.action !in ['profile_list', 'profile_create'] { return error('credential_invalid_action') }
	if c.action == 'profile_create' && !target.slots.keys().any(target.slots[it].kind == c.profile.kind) {
		return error('credential_type_mismatch')
	}
	mut requirements := map[string]app_meta.CredentialRequirement{}
	mut bindings := map[string]string{}
	for alias, slot in target.slots {
		requirements[alias] = app_meta.CredentialRequirement{ kind: slot.kind, required: true, description: slot.description }
		if slot.profile != '' { bindings[alias] = slot.profile }
	}
	view := s.edit_profiles(c)!
	return View{ catalog: Catalog{ ...view.catalog, requirements: requirements, bindings: bindings } }
}

// Inventory only references, never copy profile values into a Workbench response.
fn environment_usage(path string) !map[string][]string {
	mut usage := map[string][]string{}
	for source in config.runtime_config_sources(path)! {
		text := os.read_file(source.path)!
		doc := toml.parse_text(text)!
		for id, engine in doc.value('engines').as_map() {
			fields := engine.as_map()
			entry := fields['entry'] or { continue }
			identity := app_bundle.engine_identity(path, id) or { continue }
			if entry.string().starts_with('builtin:') && identity.app_id == '' {
				target := builtin_application(source.path, text, engine)!
				for alias, slot in target.slots {
					if slot.profile != '' {
						usage[slot.profile] << target.entry + ' (' + id + ') · ' + alias
					}
				}
				continue
			}
			if identity.app_id == '' { continue }
			store := for_application(path, identity)!
			for alias, b in store.state()!.bindings {
				usage[b.profile] << id + ' · ' + alias
			}
		}
	}
	return usage
}

fn (s Store) environment_profiles(path string, c Change) !View {
	if c.action !in ['profile_list', 'profile_create', 'profile_rotate', 'profile_delete'] {
		return error('credential_invalid_action')
	}
	usage := environment_usage(path)!
	if c.action == 'profile_delete' && c.name in usage { return error('credential_in_use') }
	view := s.edit_profiles(c)!
	if s.root != '' { return view }
	return View{ catalog: Catalog{ ...view.catalog, usage: usage } }
}

fn (s Store) bind_builtin(path string, slot BuiltinApplication, id string, option string, profile string) ! {
	// Preserve comments and formatting outside the one option in a standard TOML table.
	mut lines := slot.text.split('\n')
	mut inside := false
	mut found := false
	mut insert_at := -1
	for i, line in lines {
		clean := line.all_before('#').trim_space()
		if clean.starts_with('[') {
			inside = clean == '[engines.' + id + '.options]'
			if inside { insert_at = i + 1 }
		}
		if !inside || clean.all_before('=').trim_space() != option { continue }
		if found || !clean.contains('=') { return error('credential_reference_ambiguous') }
		lines[i] = line.replace_once(clean, option + ' = "' + profile + '"')
		found = true
	}
	if !found {
		if insert_at < 0 { return error('credential_reference_missing') }
		lines.insert(insert_at, option + ' = "' + profile + '"')
	}
	next := lines.join('\n')
	doc := toml.parse_text(next)!
	if doc.value('engines').as_map()[id]!.as_map()['options']!.as_map()[option]!.string() != profile {
		return error('credential_reference_invalid')
	}
	config.load_runtime_plan_with_overrides(path, {
		slot.path: next
	})!
	s.directory(true)!
	mut store := admin_state_store.FileStore.new(s.environment)!
	store.publish_config_files([admin_state_store.ConfigFileChange{ path: slot.path, original: slot.text, value: next }], fn () ! {}, fn [path] () ! {
		config.load_runtime_plan_file(path)!
	})!
}
