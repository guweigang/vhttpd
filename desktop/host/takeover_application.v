module host

import app_bundle
import app_meta
import config
import os

pub struct TakeoverApplicationTarget {
pub:
	binding      ApplicationBinding
	local_engine string
	open_app_id  string
	label        string
}

fn takeover_source_open_app_id(binding ApplicationBinding) !string {
	if !os.is_file(binding.source.config_path) { return '' }
	source := validate_binding_source(binding)!
	return app_meta.read_open_app_id(source.workdir)
}

pub fn takeover_application_targets(path string) ![]TakeoverApplicationTarget {
	bindings := load_application_bindings()!
	servers := load_remote_servers() or { []RemoteServer{} }
	profiles := load_remote_profiles() or { []RemoteProfile{} }
	mut targets := []TakeoverApplicationTarget{}
	plan := config.load_runtime_plan_file(path)!

	for engine, definition in plan.engines {
		if definition.kind != 'vjsx' { continue }
		root := app_bundle.engine_source_root(path, engine) or { continue }
		meta := app_meta.read(root) or { continue }
		local_open_app_id := app_meta.read_open_app_id(root)!
		for b in bindings {
			if b.phase != 'installed' || b.server_id == '' || b.app_id != meta.id { continue }
			source_open_app_id := takeover_source_open_app_id(b)!
			open_app_id := if source_open_app_id != '' { source_open_app_id } else { local_open_app_id }

			server_name := servers.filter(it.id == b.server_id)
			profile_name := profiles.filter(it.id == b.environment_id && it.server_id == b.server_id)
			location := (if server_name.len == 1 { server_name[0].name } else { b.server_id }) + ' / ' + (if profile_name.len == 1 {
				profile_name[0].name
			} else {
				b.environment_id
			})
			targets << TakeoverApplicationTarget{ binding: b, local_engine: engine, open_app_id: open_app_id, label: b.component + ' · ' + location + ' · ' + b.installation_id[..8] + ' · ' + engine }
		}
	}

	return targets
}

pub fn (target TakeoverApplicationTarget) key() string {
	return target.binding.installation_id + '/' + target.local_engine
}

pub fn project_uses_application_meta(path string) bool {
	sources := config.runtime_config_sources(path) or { return true }
	for source in sources {
		root := app_bundle.application_source_root(source.path, os.dir(path)) or { return true }
		if root != '' { return true }
	}
	return false
}

// A shared runtime can host multiple apps and several copies of the same app.
// Require both application identity and ownership of the selected local engine.
pub fn takeover_targets_for_application(targets []TakeoverApplicationTarget, application RuntimeApplication) []TakeoverApplicationTarget {
	if application.identity_error != '' || application.identity.app_id == '' {
		return []TakeoverApplicationTarget{}
	}
	engines := application.engines.filter(it.kind == 'vjsx').map(it.id)
	return targets.filter(it.binding.app_id == application.identity.app_id && it.local_engine in engines)
}
