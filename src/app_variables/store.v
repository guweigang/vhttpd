module app_variables

import admin_state_store
import app_bundle
import app_meta
import egress
import crypto.sha256
import json2 as json
import os

pub struct Store {
	workspace string
	root         string
	key          string
	legacy_path  string
	declarations map[string]app_meta.Variable
	environment  string
	manifest     app_meta.Manifest
	builtin_id   string
	builtin_type string
}

pub struct Entry {
pub:
	name       string
	value      string
	secret     bool
	secret_required bool
	configured bool
	required   bool
}

pub struct View {
pub:
	entries                []Entry
	can_import_credentials bool
	scoped_credentials bool
	catalog Catalog
}

pub struct CopyResponse {
pub:
	value ?string
}

pub struct Request {
pub:
	builtin_entry string
	app_id                string
	installation_id       string
	change                Change
	include_import_status bool
}

pub struct Change {
pub:
	health egress.HealthCheck
	action string
	name   string
	value  string
	secret bool
	keep_value bool
	profile Profile
	custom_template app_meta.CredentialTemplate
	expected        string
}

struct StoredValue {
	deployment string
	value      string
	secret     bool
}

struct StoredState {
mut:
	credentials          bool // Legacy binding marker, cleared after migration.
	imported_credentials bool
	values               map[string]StoredValue
	bindings             map[string]Binding
}

pub fn for_engine(config_path string, engine_id string) !Store {
	identity := app_bundle.engine_identity(config_path, engine_id)!
	return with_engine_declarations(config_path, engine_id, identity)
}

pub fn apply_for_engine(config_path string, engine_id string, request Request) !View {
	if request.builtin_entry != '' {
		if request.app_id != '' || request.installation_id != '' || engine_id == '@environment' {return error('application_variables_target_changed')}
		env := environment_store(config_path)!
		return env.builtin_profiles(config_path, engine_id, request.builtin_entry, request.change)
	}
	if request.change.action.starts_with('profile_') && engine_id == '@environment' && request.app_id == '' && request.installation_id == '' {
		env := environment_store(config_path)!
		if request.change.action == 'profile_create' && request.change.custom_template.fields.len > 0 {
			meta := app_meta.Manifest{ credential_templates: {
				request.change.profile.kind: request.change.custom_template
			} }
			meta.validate_credentials()!
			scoped := Store{ ...env, manifest: meta }
			return scoped.edit_profiles(request.change)
		}
		return env.environment_profiles(config_path, request.change)
	}
	store := request_store(config_path, engine_id, request)!
	if request.change.action.starts_with('profile_network_') {
		return store.edit_network(request.change)
	}
	if request.change.action == 'profile_delete' {
		return store.environment_profiles(config_path, request.change)
	}
	if request.change.action.starts_with('profile_') { return store.edit_profiles(request.change) }
	change := if request.include_import_status && request.change.action in [
		'managed_set',
		'managed_delete',
	] {
		Change{ ...request.change, action: request.change.action.all_after('managed_') }
	} else {
		request.change
	}
	entries := store.apply(change)!
	return View{ entries: entries, can_import_credentials: store.can_import_credentials()!, scoped_credentials: true }
}

pub fn copy_for_engine(config_path string, engine_id string, request Request) !string {
	store := request_store(config_path, engine_id, request)!
	return store.lookup(request.change.name) or { error('application_variable_unavailable') }
}

fn request_store(config_path string, engine_id string, request Request) !Store {
	identity := app_bundle.engine_identity(config_path, engine_id)!
	if identity.app_id != request.app_id || identity.installation_id != request.installation_id {
		return error('application_variables_target_changed')
	}
	return with_engine_declarations(config_path, engine_id, identity)
}

fn with_engine_declarations(config_path string, engine_id string, identity app_bundle.ApplicationIdentity) !Store {
	store := for_application(config_path, identity)!
	root := app_bundle.engine_source_root(config_path, engine_id)!
	manifest := app_meta.read(root)!
	if manifest.id != identity.app_id { return error('application_variables_target_changed') }
	// The environment may contain unrelated apps. Never fall back to its
	// credentials file for a component with a different owning directory.
	boundary := os.abs_path(os.dir(config_path))
	mut directory := root
	for directory != boundary {
		if os.is_link(directory) || os.dir(directory) == directory {
			return Store{ ...store, manifest: manifest, declarations: manifest.variables }
		}
		directory = os.dir(directory)
	}
	return Store{ ...store, manifest: manifest, declarations: manifest.variables,
		legacy_path: os.join_path(root, '.runtime', 'credentials.json') }
}

pub fn for_application(config_path string, identity app_bundle.ApplicationIdentity) !Store {
	if config_path == '' || !app_meta.valid_id(identity.app_id) {
		return error('application_variables_identity_required')
	}
	key := if identity.installation_id == '' { identity.app_id } else { identity.installation_id }
	if !app_meta.valid_id(key) { return error('application_variables_identity_required') }
	config_file := os.abs_path(config_path)
	return Store{
		environment: os.join_path(os.dir(config_file), '.runtime')
		root:        os.join_path(os.dir(config_file), '.runtime', app_bundle.private_variables_dir,
			sha256.hexhash(os.file_name(config_file))[..16])
		key:         key
	}
}

pub fn valid_name(name string) bool {
	return app_meta.valid_variable_name(name)
}

fn (s Store) open() !admin_state_store.FileStore {
	for path in [os.dir(os.dir(s.root)), os.dir(s.root), s.root, os.join_path(s.root, 'apps'),
		os.join_path(s.root, 'apps', s.key + '.json')] {
		if os.is_link(path) { return error('application_variables_unsafe_path') }
	}
	return admin_state_store.FileStore.new(s.root)
}

fn decode_state(raw string) !StoredState {
	if raw == '' { return StoredState{} }
	return json.decode[StoredState](raw) or { error('application_variables_invalid_store') }
}

fn (s Store) state() !StoredState {
	if s.root == '' || !os.exists(s.root) { return StoredState{} }
	mut store := s.open()!
	entry := store.get('apps', s.key) or {
		if err.msg().starts_with('admin_state_store_key_missing:') { return StoredState{} }
		return err
	}
	state := decode_state(entry.value)!
	if !state.credentials || !s.private_credentials_exists() { return state }
	store.update('apps', s.key, fn [s] (raw string) !string {
		current := decode_state(raw)!
		if !current.credentials { return raw }
		return json.encode(s.import_credentials(current)!, escape_unicode: true)
	})!
	return decode_state(store.get('apps', s.key)!.value)
}

fn (s Store) can_import_credentials() !bool {
	state := s.state()!
	return !state.imported_credentials && s.private_credentials_exists()
}

fn (s Store) import_credentials(state StoredState) !StoredState {
	mut values := s.read_legacy()!
	for name, value in state.values {
		values[name] = value
	}
	if values.len > 256 { return error('application_variables_limit') }
	return StoredState{ ...state, credentials: false, imported_credentials: true, values: values }
}

pub fn private_path(path string) bool {
	normalized := path.replace('\\', '/').to_lower().split('/')
	return app_bundle.private_variables_dir in normalized || ('.runtime' in normalized
		&& (normalized.last() == 'credentials.json' || 'credentials' in normalized || 'network' in normalized))
}

pub fn (s Store) declares(name string) bool {
	return name in s.declarations
}

pub fn (s Store) lookup(name string) ?string {
	if !valid_name(name) { return none }
	state := s.state() or { return none }
	if value := state.values[name] { return value.value }
	declaration := s.declarations[name] or { return none }
	return declaration.default_value
}

pub fn (s Store) list() ![]Entry {
	values := s.state()!.values
	mut names := values.keys()
	for name in s.declarations.keys() {
		if name !in values { names << name }
	}
	names.sort()
	mut entries := []Entry{cap: names.len}
	for name in names {
		declaration := s.declarations[name] or { app_meta.Variable{} }
		value := values[name] or { StoredValue{} }
		secret := value.secret || declaration.secret
		entries << Entry{
			name:       name
			value:      if secret {
				''
			} else if name in values {
				value.value
			} else {
				declaration.default_value or { '' }
			}
			secret:     secret
			secret_required: declaration.secret
			configured: name in values || declaration.default_value != none
			required:   declaration.required
		}
	}
	return entries
}

// Preview the declared requirements against the destination installation.
pub fn missing_requirements(config_path string, identity app_bundle.ApplicationIdentity, manifest app_meta.Manifest) ![]string {
	names, _ := deployment_requirements(config_path, identity, manifest)!
	return names
}

pub fn deployment_requirements(config_path string, identity app_bundle.ApplicationIdentity, manifest app_meta.Manifest) !([]string, Catalog) {
	if identity.app_id == '' || (manifest.variables.len == 0 && manifest.credentials.len == 0) {
		return []string{}, Catalog{}
	}
	store := for_application(config_path, identity)!
	declared := Store{ ...store, manifest: manifest, declarations: manifest.variables }
	mut missing := declared.list()!.filter(it.required && !it.configured).map(it.name)
	if manifest.credentials.len == 0 { return missing, Catalog{} }
	catalog := declared.catalog()!
	for alias, req in manifest.credentials {
		if req.required && !catalog.profiles.any(it.id == catalog.bindings[alias] && it.kind == req.kind) {
			missing << 'credentials.' + alias
		}
	}
	return missing, catalog
}

pub fn (s Store) apply(change Change) ![]Entry {
	if change.action == 'list' { return s.list() }
	if change.action in ['import_scoped_credentials', 'import_credentials', 'bind_credentials'] {
		if !s.private_credentials_exists() { return error('application_variables_unsafe_credentials') }
		mut store := s.open()!
		store.update('apps', s.key, fn [s] (raw string) !string {
			state := decode_state(raw)!
			if state.imported_credentials { return raw }
			return json.encode(s.import_credentials(state)!, escape_unicode: true)
		})!
		return s.list()
	}
	// Older clients use "set" for value updates and preserve existing secrecy.
	explicit_type := change.action == 'set_with_secret'
	if !valid_name(change.name) || change.value.len > 8192
		|| change.action !in ['set', 'set_with_secret', 'delete'] || (change.keep_value && !explicit_type) {
		return error('application_variables_invalid_change')
	}
	declaration := s.declarations[change.name] or { app_meta.Variable{} }
	if explicit_type && !change.secret && declaration.secret {
		return error('application_variable_requires_secret')
	}
	mut store := s.open()!
	store.update('apps', s.key, fn [s, change, declaration, explicit_type] (raw string) !string {
		mut state := decode_state(raw)!
		if state.credentials && s.private_credentials_exists() { state = s.import_credentials(state)! }
		mut values := state.values.clone()
		if change.action == 'delete' {
			values.delete(change.name)
		} else {
			if values.len >= 256 && change.name !in values {
				return error('application_variables_limit')
			}
			previous := values[change.name] or {
				if change.keep_value { return error('application_variable_unavailable') }
				StoredValue{}
			}
			values[change.name] = StoredValue{
				value: if change.keep_value { previous.value } else { change.value }
				secret: declaration.secret || change.secret || (!explicit_type && previous.secret)
			}
		}
		return json.encode(StoredState{ ...state, values: values }, escape_unicode: true)
	})!
	return s.list()
}

fn decode_legacy(raw string) !map[string]json.Any {
	return json.decode[map[string]json.Any](raw) or { error('application_variables_invalid_credentials') }
}

fn (s Store) private_credentials_exists() bool {
	if s.legacy_path == '' { return false }
	info := os.lstat(s.legacy_path) or { return false }
	if info.get_filetype() != .regular || info.size > 1048576 || os.is_link(os.dir(s.legacy_path)) {
		return false
	}
	$if !windows {
		if info.mode & 0o077 != 0 { return false }
	}
	return true
}

fn (s Store) read_legacy() !map[string]StoredValue {
	if !s.private_credentials_exists() { return error('application_variables_unsafe_credentials') }
	fields := decode_legacy(os.read_file(s.legacy_path)!)!
	mut values := map[string]StoredValue{}
	for name, value in fields {
		if valid_name(name) {
			values[name] = StoredValue{
				value:  if value is string {
					value
				} else {
					json.encode(value)
				}
				secret: true
			}
		}
	}
	return values
}
