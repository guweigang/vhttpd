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
	operation string
	values    map[string]string
}

pub fn prepare_deployment(config_path string, installation app_bundle.Installation, manifest app_meta.Manifest, operation string, names []string, values map[string]string) !Provision {
	validate_deployment_input(names, values)!
	if manifest.variables.len == 0 { return Provision{} }
	if installation.app_id != manifest.id || installation.id == '' || operation == '' {
		return error('application_variables_target_changed')
	}
	store := for_application(config_path, app_bundle.ApplicationIdentity{
		app_id:          installation.app_id
		installation_id: installation.id
	})!
	declared := Store{ ...store, declarations: manifest.variables }
	missing := declared.list()!.filter(it.required && !it.configured).map(it.name)
	if missing.any(it !in values) { return error('application_variables_target_changed') }
	return Provision{ store: store, manifest: manifest, operation: operation, values: values }
}

pub fn (p Provision) apply() ! {
	if p.operation == '' { return }
	mut store := p.store.open()!
	store.update('apps', p.store.key, fn [p] (raw string) !string {
		mut state := decode_state(raw)!
		needs_migration := state.credentials
		if needs_migration { state = p.store.import_credentials(state)! }
		before_count := state.values.len
		for name, declaration in p.manifest.variables {
			if !declaration.required || declaration.default_value != none || name in state.values {
				continue
			}
			value := p.values[name] or { return error('application_variables_target_changed') }
			state.values[name] = StoredValue{ value: value, secret: declaration.secret, deployment: p.operation }
		}
		if state.values.len == before_count && !needs_migration { return raw }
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
			if current := state.values[name] {
				if current.deployment == p.operation && current.value == p.values[name] {
					state.values.delete(name)
				}
			}
		}
		return json.encode(state)
	})!
}
