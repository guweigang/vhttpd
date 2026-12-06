module host

import app_bundle
import app_meta
import os

fn test_target_deployment_uses_existing_installation_identity() {
	target := RuntimeApplication{
		identity: app_bundle.ApplicationIdentity{ component: 'bodytest', app_id: 'source-id', installation_id: 'existing-id' }
	}
	assert target_deployment_installation([target], 'different-slot', 'source-id')! == ''
	assert target_deployment_installation([target, target], 'bodytest', 'source-id')! == 'existing-id'
	mut rejected := false
	target_deployment_installation([target], 'bodytest', 'another-id') or { rejected = true }
	assert rejected
}

fn test_source_for_local_application_follows_engine_configuration() {
	root := os.join_path(os.real_path(os.temp_dir()), 'app-deploy-source-' + new_remote_id()!)
	defer { os.rmdir_all(root) or {} }
	app := os.join_path(root, 'apps', 'bodytest')
	os.mkdir_all(app)!
	config_path := os.join_path(root, 'vhttpd.toml')
	os.write_file(config_path, 'version = 2\ninclude = ["apps/bodytest/component.toml"]\n')!
	os.write_file(os.join_path(app, 'component.toml'), '[engines.bodytest]\nkind = "vjsx"\nentry = "main.mjs"\n')!
	meta := app_meta.initialize(app, 'bodytest', 'component.toml')!
	application := RuntimeApplication{
		id:       'bodytest'
		identity: app_bundle.ApplicationIdentity{ app_id: meta.id }
		engines:  [ApplicationItem{ id: 'bodytest', kind: 'vjsx' }]
	}
	source := local_application_deploy_source(config_path, application)!
	assert source.workdir == app
	assert source.config_path == os.join_path(app, 'component.toml')
}
