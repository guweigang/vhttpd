module app_variables

import app_bundle
import app_meta
import os

fn test_deployment_provisions_only_missing_values_and_rolls_back_its_own_changes() {
	root := os.join_path(os.temp_dir(), 'vhttpd-vars-' + os.getpid().str()) + '-provision'
	defer { os.rmdir_all(root) or {} }
	config_path := os.join_path(root, 'vhttpd.toml')
	identity := app_bundle.ApplicationIdentity{
		app_id:          '11111111-1111-1111-1111-111111111111'
		installation_id: '22222222-2222-2222-2222-222222222222'
	}
	installation := app_bundle.Installation{ id: identity.installation_id, app_id: identity.app_id }
	store := for_application(config_path, identity)!
	store.apply(Change{ action: 'set', name: 'EXISTING', value: 'production' })!
	manifest := app_meta.Manifest{
		id:        identity.app_id
		variables: {
			'EXISTING': app_meta.Variable{ required: true }
			'KEEP':     app_meta.Variable{ required: true }
			'TOKEN':    app_meta.Variable{ required: true, secret: true }
			'DEFAULT':  app_meta.Variable{ required: true, default_value: 'fallback' }
		}
	}
	names := ['KEEP', 'TOKEN']
	assert missing_requirements(config_path, identity, manifest)! == names
	mut refused := false
	prepare_deployment(config_path, installation, manifest, 'run1', names, {
		'TOKEN': ' '
	}) or { refused = true }
	assert refused
	provision := prepare_deployment(config_path, installation, manifest, 'run1', names,
		{
			'KEEP':  'original'
			'TOKEN': 'fixture'
		})!
	assert store.lookup('TOKEN') == none
	provision.apply()!
	provision.apply()!
	assert store.lookup('TOKEN')? == 'fixture'
	assert store.list()!.any(it.name == 'TOKEN' && it.secret && it.value == '')
	assert store.lookup('EXISTING')? == 'production'
	store.apply(Change{ action: 'set', name: 'KEEP', value: 'later edit' })!
	provision.rollback()!
	provision.rollback()!
	assert store.lookup('TOKEN') == none
	assert store.lookup('KEEP')? == 'later edit'
	assert store.lookup('EXISTING')? == 'production'
}

fn test_stale_variable_preview_does_not_change_the_store() {
	root := os.join_path(os.temp_dir(), 'vhttpd-vars-' + os.getpid().str()) + '-stale'
	defer { os.rmdir_all(root) or {} }
	config_path := os.join_path(root, 'vhttpd.toml')
	identity := app_bundle.ApplicationIdentity{
		app_id:          '11111111-1111-1111-1111-111111111111'
		installation_id: '22222222-2222-2222-2222-222222222222'
	}
	installation := app_bundle.Installation{ id: identity.installation_id, app_id: identity.app_id }
	store := for_application(config_path, identity)!
	store.apply(Change{ action: 'set', name: 'EXISTING', value: 'production' })!
	manifest := app_meta.Manifest{
		id:        identity.app_id
		variables: {
			'EXISTING': app_meta.Variable{ required: true }
			'TOKEN':    app_meta.Variable{ required: true }
		}
	}
	provision := prepare_deployment(config_path, installation, manifest, 'run1', ['TOKEN'], {
		'TOKEN': 'fixture'
	})!
	store.apply(Change{ action: 'delete', name: 'EXISTING' })!
	mut refused := false
	provision.apply() or { refused = err.msg() == 'application_variables_target_changed' }
	assert refused
	assert store.lookup('TOKEN') == none
}
