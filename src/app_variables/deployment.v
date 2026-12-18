module app_variables

import app_bundle
import app_meta
import json2 as json

// The same bounded request fits in a Workbench SSH command after encoding.
pub const deployment_input_limit = 8000

pub fn deployment_input_too_large(values map[string]string) bool {
	return json.encode(values).len > deployment_input_limit
}

pub fn validate_deployment_input(names []string, values map[string]string) ! {
	if names.len != values.len || deployment_input_too_large(values) {
		return error('application_variables_required')
	}
	for name in names {
		if values[name].trim_space() == '' { return error('application_variables_required') }
	}
}

pub struct Provision {
	store     Store
	manifest  app_meta.Manifest
	previous  map[string]Binding
	operation string
	values    map[string]string
}

pub fn prepare_deployment(config_path string, installation app_bundle.Installation, manifest app_meta.Manifest, operation string, names []string, values map[string]string) !Provision {
	validate_deployment_input(names, values)!
	if manifest.variables.len == 0 && manifest.credentials.len == 0 { return Provision{} }
	if installation.app_id != manifest.id || installation.id == '' || operation == '' {
		return error('application_variables_target_changed')
	}
	store := for_application(config_path, app_bundle.ApplicationIdentity{
		app_id:          installation.app_id
		installation_id: installation.id
	})!
	declared := Store{ ...store, declarations: manifest.variables, manifest: manifest }
	missing := declared.list()!.filter(it.required && !it.configured).map(it.name)
	if missing.any(it !in values) { return error('application_variables_target_changed') }
	for alias, req in manifest.credentials {
		if !req.required { continue }
		if id := values['credentials.' + alias] {
			declared.checked(id, req.kind) or { return error('application_variables_required') }
		} else {
			declared.credentials(alias) or { return error('application_variables_required') }
		}
	}
	return Provision{ store: declared, manifest: manifest, operation: operation, values: values, previous: declared.state()!.bindings }
}

pub fn (p Provision) apply() ! {
	if p.operation == '' { return }
	mut store := p.store.open()!
	store.update('apps', p.store.key, fn [p] (raw string) !string {
		mut state := decode_state(raw)!
		before_count := state.values.len
		mut bound := false
		for alias, req in p.manifest.credentials {
			if !req.required { continue }
			current := state.bindings[alias]
			if current.kind == req.kind && current.profile != '' {
				if _ := p.store.checked(current.profile, req.kind) { continue }
			}
			id := p.values['credentials.' + alias] or { return error('application_variables_target_changed') }
			p.store.checked(id, req.kind) or { return error('application_variables_target_changed') }
			if current != p.previous[alias] { return error('application_variables_target_changed') }
			state.bindings[alias] = Binding{ profile: id, kind: req.kind, deployment: p.operation }
			bound = true
		}
		for name, declaration in p.manifest.variables {
			if !declaration.required || declaration.default_value != none || name in state.values {
				continue
			}
			value := p.values[name] or { return error('application_variables_target_changed') }
			state.values[name] = StoredValue{ value: value, secret: declaration.secret, deployment: p.operation }
		}
		if !bound && state.values.len == before_count { return raw }
		if state.values.len > 256 { return error('application_variables_limit') }
		return json.encode(state)
	})!
}

pub fn (p Provision) rollback() ! {
	if p.values.len == 0 { return }
	mut store := p.store.open()!
	store.update('apps', p.store.key, fn [p] (raw string) !string {
		mut state := decode_state(raw)!
		for name in p.values.keys() {
			if name.starts_with('credentials.') {
				alias := name.all_after('credentials.')
				if state.bindings[alias].deployment == p.operation {
					if prior := p.previous[alias] {
						state.bindings[alias] = prior
					} else {
						state.bindings.delete(alias)
					}
				}
				continue
			}
			if current := state.values[name] {
				if current.deployment == p.operation && current.value == p.values[name] {
					state.values.delete(name)
				}
			}
		}
		return json.encode(state)
	})!
}
