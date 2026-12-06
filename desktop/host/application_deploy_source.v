module host

import app_bundle
import app_meta
import os

pub fn local_application_deploy_source(config_path string, application RuntimeApplication) !Project {
	binding := binding_for_application('', config_path, application)!
	if binding.installation_id != '' { return validate_binding_source(binding) }
	if application.identity.app_id == '' || application.identity_error != ''
		|| application.identity.installation_id != '' {
		return error('application_binding_missing')
	}
	mut root := ''
	for engine in application.engines {
		candidate := app_bundle.engine_source_root(config_path, engine.id)!
		if root != '' && candidate != root { return error('application_binding_ambiguous') }
		root = candidate
	}
	if root == '' { return error('application_binding_missing') }
	meta := app_meta.read(root)!
	if meta.id != application.identity.app_id {
		return error('application_binding_mismatch')
	}
	return project_from_file(os.join_path(root, meta.entry), root)
}
