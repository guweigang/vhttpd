module app_variables

import app_meta
import app_bundle
import json2 as json
import os

fn test_profile_binding_and_rotation() ! {
	root := os.join_path(os.temp_dir(), 'profile-' + app_meta.new_id()!)
	defer { os.rmdir_all(root) or {} }
	os.mkdir_all(root)!
	config_path := root + '/vhttpd.toml'
	os.write_file(config_path, '[engines.site]\nkind="vjsx"\nentry="main.mts"\n')!
	meta := app_meta.initialize(root, 'site', 'component.toml')!
	req := Request{ app_id: meta.id, include_import_status: true }
	manifest := app_meta.Manifest{
		...meta
		credentials: {
			'storage': app_meta.CredentialRequirement{ kind: 'aliyun', required: true }
		}
	}
	os.write_file(root + '/app.json', json.encode(manifest))!
	store := for_engine(config_path, 'site')!
	profile := Profile{
		kind:   'aliyun'
		name:   'Production'
		values: {
			'accessKeyId':     'example-ak'
			'accessKeySecret': 'example-sk'
		}
	}
	create := Change{ action: 'profile_create', name: 'ali-prod', profile: profile }
	view := apply_for_engine(config_path, 'site', Request{ ...req, change: create })!
	assert view.catalog.profiles.len == 1
	assert view.catalog.requirements['storage'].kind == 'aliyun'
	assert !json.encode(view).contains('example-sk')
	if _ := store.credentials('storage') {
		assert false
	}
	if _ := store.edit_profiles(create) {
		assert false
	}
	if _ := store.edit_profiles(Change{ ...create, name: '../outside' }) {
		assert false
	}
	if _ := store.edit_profiles(Change{ action: 'profile_bind', name: 'undeclared', value: 'ali-prod' }) {
		assert false
	}
	bind := Change{ action: 'profile_bind', name: 'storage', value: 'ali-prod' }
	apply_for_engine(config_path, 'site', Request{ ...req, change: bind })!
	assert store.credentials('storage')!['accessKeyId'] == 'example-ak'
	assert store.lookup('storage') == none
	if _ := store.edit_profiles(Change{ ...create, action: 'profile_delete' }) {
		assert false
	}
	if _ := store.credentials('ali-prod') {
		assert false
	}
	if _ := store.edit_profiles(Change{
		...create
		action:  'profile_rotate'
		profile: Profile{
			kind:   'aliyun'
			values: {
				'accessKeyId': 'partial'
			}
		}
	}) {
		assert false
	}
	assert store.credentials('storage')!['accessKeySecret'] == 'example-sk'
	store.edit_profiles(Change{
		...create
		action:  'profile_rotate'
		profile: Profile{
			kind:   'aliyun'
			values: {
				'accessKeyId':     'new'
				'accessKeySecret': 'rotated'
			}
		}
	})!
	assert store.credentials('storage')!['accessKeySecret'] == 'rotated'
	assert for_acme(config_path, 'aliesa', 'ali-prod')!.credentials('dns')!['accessKeyId'] == 'new'
	if _ := for_acme(config_path, 'cloudflare', 'ali-prod')!.credentials('dns') {
		assert false
	}
	store.edit_profiles(Change{ action: 'profile_unbind', name: 'storage' })!
	if _ := store.credentials('storage') {
		assert false
	}
	installation := app_bundle.Installation{ app_id: meta.id, id: app_meta.new_id()! }
	identity := app_bundle.ApplicationIdentity{ app_id: meta.id, installation_id: installation.id }
	names, catalog := deployment_requirements(config_path, identity, manifest)!
	assert names == ['credentials.storage']
	assert catalog.profiles[0].id == 'ali-prod'
	provision := prepare_deployment(config_path, installation, manifest, 'deploy', names, {
		'credentials.storage': 'ali-prod'
	})!
	provision.apply()!
	assert missing_requirements(config_path, identity, manifest)!.len == 0
	provision.rollback()!
	assert missing_requirements(config_path, identity, manifest)! == names
	path := root + '/.runtime/credentials/ali-prod.json'
	assert private_path(path)
	assert !app_bundle.safe_path('.runtime/credentials/ali-prod.json')
	$if !windows {
		assert os.stat(path)!.mode & 0o077 == 0
		os.chmod(path, 0o644)!
		if _ := store.profile('ali-prod') {
			assert false
		}
		os.chmod(path, 0o600)!
		os.symlink(path, root + '/.runtime/credentials/link.json')!
		if _ := store.profile('link') {
			assert false
		}
	}
	store.edit_profiles(Change{ ...create, action: 'profile_delete' })!
	assert !os.exists(path)
}

fn test_custom_credentials_and_manifest_validation() ! {
	base := '{"schema_version":1,"id":"11111111-1111-1111-1111-111111111111","name":"site","version":"1.0.0","entry":"component.toml","credential_templates":{"my-api":{"fields":{"key":{"required":true,"secret":true}}}},"credentials":{"service":{"type":"my-api","required":true}}}'
	manifest := app_meta.parse(base)!
	assert manifest.credentials['service'].required
	assert manifest.templates()!['my-api'].fields['key'].secret
	for invalid in [base.replace('my-api', 'aliyun'),
		base.replace('"required":true', '"required":"yes"'),
		base.replace('"secret":true', '"default":"leak"')] {
		if _ := app_meta.parse(invalid) {
			assert false
		}
	}
}

fn test_deployment_custom_template_and_binding_repair() ! {
	root := os.join_path(os.temp_dir(), 'profile-custom-' + app_meta.new_id()!)
	defer { os.rmdir_all(root) or {} }
	os.mkdir_all(root)!
	path := os.join_path(root, 'vhttpd.toml')
	template := app_meta.CredentialTemplate{ fields: {
		'key': app_meta.CredentialField{ required: true }
	} }
	manifest := app_meta.Manifest{
		id:                   app_meta.new_id()!
		credential_templates: {
			'image-api': template
		}
		credentials:          {
			'images': app_meta.CredentialRequirement{ kind: 'image-api', required: true }
		}
	}
	installation := app_bundle.Installation{ app_id: manifest.id, id: app_meta.new_id()! }
	identity := app_bundle.ApplicationIdentity{ app_id: manifest.id, installation_id: installation.id }
	base := for_application(path, identity)!
	store := Store{ ...base, manifest: manifest }
	for id in ['image-test', 'image-prod'] {
		change := Change{
			action:          'profile_create'
			name:            id
			profile:         Profile{ kind: 'image-api', values: {
				'key': id + '-private'
			} }
			custom_template: template
		}
		view := apply_for_engine(path, '@environment', Request{ change: change })!
		assert !json.encode(view).contains('-private')
	}
	store.edit_profiles(Change{ action: 'profile_bind', name: 'images', value: 'image-test' })!
	assert store.credentials('images')!['key'] == 'image-test-private'
	file := os.join_path(root, '.runtime', 'credentials', 'image-test.json')
	os.rename(file, file + '.offline')!
	names := missing_requirements(path, identity, manifest)!
	assert names == ['credentials.images']
	provision := prepare_deployment(path, installation, manifest, 'replace', names, {
		'credentials.images': 'image-prod'
	})!
	provision.apply()!
	assert store.credentials('images')!['key'] == 'image-prod-private'
	provision.rollback()!
	os.rename(file + '.offline', file)!
	assert store.credentials('images')!['key'] == 'image-test-private'
}
