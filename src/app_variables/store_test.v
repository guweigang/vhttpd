module app_variables

import admin_state_store
import app_bundle
import app_meta
import json2 as json
import os

fn fixture_root() string {
	return os.join_path(os.temp_dir(), 'vhttpd-vars-' + os.getpid().str())
}

fn test_copy_returns_only_the_requested_value_for_the_bound_application() ! {
	root := fixture_root() + '-copy'
	defer { os.rmdir_all(root) or {} }
	os.mkdir_all(root)!
	manifest := app_meta.initialize(root, 'fixture', 'component.toml')!
	config_path := os.join_path(root, 'vhttpd.toml')
	os.write_file(config_path, '[engines.fixture]\nkind="vjsx"\nentry="main.mjs"\n')!
	request := Request{app_id: manifest.id}
	apply_for_engine(config_path, 'fixture', Request{
		...request
		change: Change{action: 'set', name: 'TOKEN', value: 'synthetic\nvalue', secret: true}
	})!
	list := apply_for_engine(config_path, 'fixture', Request{...request, change: Change{action: 'list'}})!
	assert list.entries[0].configured && list.entries[0].secret && list.entries[0].value == ''
	copy_request := Request{...request, change: Change{action: 'copy', name: 'TOKEN'}}
	assert copy_for_engine(config_path, 'fixture', copy_request)! == 'synthetic\nvalue'
	copy_for_engine(config_path, 'fixture', Request{
		...copy_request
		installation_id: '22222222-2222-2222-2222-222222222222'
	}) or {
		assert err.msg() == 'application_variables_target_changed'
		return
	}
	return error('wrong installation could copy a variable')
}

fn test_apps_and_environment_files_keep_separate_values() {
	root := fixture_root() + '-isolation'
	defer { os.rmdir_all(root) or {} }
	app := app_bundle.ApplicationIdentity{ app_id: '11111111-1111-1111-1111-111111111111' }
	installed := app_bundle.ApplicationIdentity{
		app_id:          app.app_id
		installation_id: '22222222-2222-2222-2222-222222222222'
	}
	local := for_application(os.join_path(root, 'dev.toml'), app)!
	other := for_application(os.join_path(root, 'prod.toml'), app)!
	remote := for_application(os.join_path(root, 'dev.toml'), installed)!
	assert local.list()!.len == 0
	local.apply(Change{ action: 'set', name: 'API_BASE_URL', value: 'local' })!
	local.apply(Change{ action: 'set', name: 'TOKEN', value: 'fixture', secret: true })!
	local.apply(Change{ action: 'set', name: 'TOKEN', value: 'updated' })!
	remote.apply(Change{ action: 'set', name: 'API_BASE_URL', value: 'remote' })!
	assert local.lookup('API_BASE_URL')? == 'local'
	assert remote.lookup('API_BASE_URL')? == 'remote'
	assert other.list()!.len == 0
	assert local.lookup('TOKEN')? == 'updated'
	assert local.list()![1] == Entry{ name: 'TOKEN', secret: true, configured: true }
	$if !windows {
		assert os.lstat(os.join_path(local.root, 'apps', app.app_id + '.json'))!.mode & 0o777 == 0o600
	}
	local.apply(Change{ action: 'delete', name: 'TOKEN' })!
	assert local.lookup('TOKEN') == none
}

fn test_credentials_are_imported_once_and_edits_use_managed_file() {
	$if windows {
		return
	}
	root := fixture_root() + '-legacy'
	defer { os.rmdir_all(root) or {} }
	os.mkdir_all(os.join_path(root, '.runtime'))!
	app := app_bundle.ApplicationIdentity{ app_id: '11111111-1111-1111-1111-111111111111' }
	store := Store{ ...for_application(os.join_path(root, 'vhttpd.toml'), app)!,
		legacy_path: os.join_path(root, '.runtime', 'credentials.json') }
	mut file := os.open_file(store.legacy_path, 'wx', 0o600)!
	file.write_string('{"TOKEN":"legacy","COUNT":3}')!
	file.close()
	assert store.list()!.len == 0
	assert store.can_import_credentials()!
	store.apply(Change{ action: 'set', name: 'COUNT', value: 'existing' })!
	assert store.apply(Change{ action: 'import_credentials' })!.any(it.name == 'TOKEN' && it.secret && it.value == '')
	assert !store.can_import_credentials()!
	assert store.lookup('TOKEN')? == 'legacy'
	store.apply(Change{ action: 'set', name: 'TOKEN', value: 'replacement' })!
	assert store.lookup('TOKEN')? == 'replacement'
	assert store.lookup('COUNT')? == 'existing'
	assert os.read_file(store.legacy_path)! == '{"TOKEN":"legacy","COUNT":3}'
	store.apply(Change{ action: 'delete', name: 'TOKEN' })!
	assert store.apply(Change{ action: 'import_credentials' })!.all(it.name != 'TOKEN')
	assert store.lookup('TOKEN') == none
	assert os.lstat(store.legacy_path)!.mode & 0o777 == 0o600
}

fn test_legacy_binding_migrates_without_losing_deployment_overrides() {
	root := fixture_root() + '-binding'
	defer { os.rmdir_all(root) or {} }
	os.mkdir_all(os.join_path(root, '.runtime'))!
	unscoped := for_application(os.join_path(root, 'vhttpd.toml'), app_bundle.ApplicationIdentity{
		app_id: '11111111-1111-1111-1111-111111111111'
	})!
	store := Store{ ...unscoped, legacy_path: os.join_path(root, '.runtime', 'credentials.json') }
	mut file := os.open_file(store.legacy_path, 'wx', 0o600)!
	file.write_string('{"TOKEN":"old","COUNT":3}')!
	file.close()
	mut disk := admin_state_store.FileStore.new(store.root)!
	disk.update('apps', store.key, fn (_ string) !string {
		return json.encode(StoredState{ credentials: true, values: {
			'TOKEN': StoredValue{ value: 'deployment', secret: true }
		} })
	})!
	assert unscoped.lookup('COUNT') == none
	assert store.lookup('TOKEN')? == 'deployment'
	assert store.lookup('COUNT')? == '3'
	assert !store.state()!.credentials
	assert !store.can_import_credentials()!
	os.rm(store.legacy_path)!
	assert store.lookup('COUNT')? == '3'
}

fn test_credential_import_uses_only_the_owning_app_directory() ! {
	root := fixture_root() + '-scoped-import'
	defer { os.rmdir_all(root) or {} }
	wechat := root + '/apps/wechat'
	meetup := root + '/apps/meetup'
	for path in [root, wechat, meetup] { os.mkdir_all(path + '/.runtime')! }
	wechat_manifest := app_meta.initialize(wechat, 'wechat', 'component.toml')!
	meetup_manifest := app_meta.initialize(meetup, 'meetup', 'component.toml')!
	config_path := root + '/vhttpd.toml'
	os.write_file(config_path, 'version = 2\ninclude = ["apps/wechat/component.toml", "apps/meetup/component.toml"]\n')!
	os.write_file(wechat + '/component.toml', '[engines.wechat]\nkind = "vjsx"\nentry = "main.mjs"\n')!
	os.write_file(meetup + '/component.toml', '[engines.meetup]\nkind = "vjsx"\nentry = "main.mjs"\n')!
	for path in [root, wechat] {
		mut file := os.open_file(path + '/.runtime/credentials.json', 'wx', 0o600)!
		file.write_string(if path == root { '{"SHARED_FIXTURE":"shared"}' } else { '{"WECHAT_FIXTURE":"owned"}' })!
		file.close()
	}
	meetup_list := Request{app_id: meetup_manifest.id, change: Change{action: 'list'}}
	assert !apply_for_engine(config_path, 'meetup', meetup_list)!.can_import_credentials
	mut refused := false
	apply_for_engine(config_path, 'meetup', Request{
		...meetup_list
		change: Change{action: 'import_scoped_credentials'}
	}) or {
		assert err.msg() == 'application_variables_unsafe_credentials'
		refused = true
		View{}
	}
	assert refused
	assert apply_for_engine(config_path, 'meetup', meetup_list)!.entries.len == 0
	wechat_view := apply_for_engine(config_path, 'wechat', Request{
		app_id: wechat_manifest.id
		change: Change{action: 'import_scoped_credentials'}
	})!
	assert wechat_view.scoped_credentials
	assert wechat_view.entries.map(it.name) == ['WECHAT_FIXTURE']
	assert wechat_view.entries[0].secret && wechat_view.entries[0].value == ''
}

fn test_explicit_type_change_keeps_the_saved_value_and_respects_app_declarations() ! {
	root := fixture_root() + '-classification'
	defer { os.rmdir_all(root) or {} }
	base := for_application(root + '/vhttpd.toml', app_bundle.ApplicationIdentity{
		app_id: '11111111-1111-1111-1111-111111111111'
	})!
	store := Store{ ...base, declarations: {'LOCKED': app_meta.Variable{secret: true}} }
	store.apply(Change{action: 'set', name: 'TOKEN', value: 'fixture', secret: true})!
	plain := store.apply(Change{action: 'set_with_secret', name: 'TOKEN', keep_value: true})!
	assert plain.any(it.name == 'TOKEN' && !it.secret && it.value == 'fixture')
	store.apply(Change{action: 'set', name: 'TOKEN', value: 'fixture', secret: true})!
	replaced := store.apply(Change{action: 'set_with_secret', name: 'TOKEN', value: 'replacement'})!
	assert replaced.any(it.name == 'TOKEN' && !it.secret && it.value == 'replacement')
	store.apply(Change{action: 'set', name: 'LOCKED', value: 'enforced'})!
	store.apply(Change{action: 'set_with_secret', name: 'LOCKED', keep_value: true}) or {
		assert err.msg() == 'application_variable_requires_secret'
		assert store.list()!.any(it.name == 'LOCKED' && it.secret && it.secret_required && it.value == '')
		return
	}
	return error('a declared secret could be downgraded')
}
