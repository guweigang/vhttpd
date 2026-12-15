module devmcp

import crypto.sha256
import host
import json2 as json
import os
import sync
import time

const local_host_id = 'local'

@[heap]
struct GlobalTargets {
mut:
	mu &sync.Mutex = sync.new_mutex()
	projects []host.Project
	binary string
	runtime_version string
	access &host.DevelopmentAccess
	scopes map[string]&host.DevelopmentAccess
	sources map[string]&host.DevelopmentAccess
	revision u64
}

fn initial_revision() u64 {
	// JavaScript MCP clients must be able to represent revisions exactly.
	return u64(time.now().unix_milli()) * 1024
}

struct LocalTargetArgs {
	host_id string
	environment_id string
	application_id string
	workspace_id string
	topic string
}

struct LocalEnvironment {
	id string
	name string
	host_id string = local_host_id
	applications []ManagementApplication
	applications_known bool
}

struct SourceTarget {
	id string
	name string
}

pub fn environment_id(project host.Project) string {
	return sha256.hexhash(project.config_path)
}

pub fn (mut s Service) update_targets(projects []host.Project, binary string, version string) {
	if isnil(s.global) { return }
	mut targets := s.global
	targets.mu.@lock()
	defer { targets.mu.unlock() }
	targets.projects = projects.filter(!it.source_workspace)
	targets.binary = binary
	targets.runtime_version = version
	for key, mut access in targets.scopes {
		selection := access.selection()
		if selection.project !in targets.projects || (selection.binary != binary || selection.runtime_version != version) {
			access.revoke()
			targets.scopes.delete(key)
		}
	}
}

fn (g &GlobalTargets) local_inventory() []LocalEnvironment {
	g.mu.@lock()
	defer { g.mu.unlock() }
	mut result := []LocalEnvironment{}
	for project in g.projects {
		apps := host.development_applications(project) or {
			result << LocalEnvironment{ id: environment_id(project), name: project.name }
			continue
		}
		result << LocalEnvironment{ id: environment_id(project), name: project.name, applications_known: true, applications: apps.map(ManagementApplication{ id: it.id, label: it.label }) }
	}
	return result
}

fn (g &GlobalTargets) source_inventory() []SourceTarget {
	g.mu.@lock()
	defer { g.mu.unlock() }
	mut result := []SourceTarget{}
	for id, access in g.sources {
		result << SourceTarget{ id: id, name: os.file_name(access.source_root_path()) }
	}
	result.sort(a.id < b.id)
	return result
}

fn (mut g GlobalTargets) resolve(a LocalTargetArgs, require_app bool) !&host.DevelopmentAccess {
	g.mu.@lock()
	defer { g.mu.unlock() }
	if g.access.is_revoked() { return error('MCP service disabled') }
	if a.application_id != '' && a.environment_id == '' { return error('environment_id_required') }
	if a.host_id !in ['', local_host_id] { return error('use target tools for remote environments') }
	if a.workspace_id != '' {
		if a.environment_id != '' || a.application_id != '' { return error('choose workspace_id or environment_id/application_id') }
		return g.sources[a.workspace_id] or { error('unknown_workspace: call context_get') }
	}
	if a.environment_id == '' { return error('environment_id or workspace_id required: call context_get') }
	items := g.projects.filter(environment_id(it) == a.environment_id)
	if items.len != 1 { return error('unknown_local_environment: call context_get') }
	project := items[0]
	mut application := host.DevelopmentApplication{}
	if a.application_id != '' {
		apps := host.development_applications(project)!
		found := apps.filter(it.id == a.application_id)
		if found.len != 1 { return error('unknown_application: call context_get for the environment inventory') }
		application = found[0]
	} else if require_app {
		return error('application_id required: call context_get')
	}
	key := a.environment_id + '\n' + a.application_id
	if mut existing := g.scopes[key] {
		selection := existing.selection()
		if selection.project == project && selection.binary == g.binary
			&& selection.application.root == application.root && selection.application.config_path == application.config_path
			&& !existing.is_revoked() {
			return existing
		}
		existing.revoke()
	}
	g.revision += 1024
	access := host.new_scoped_development_access(g.access, project, application, g.binary, g.revision, g.runtime_version)
	g.scopes[key] = access
	return access
}

pub fn (mut s Service) add_source_workspace(worker host.Worker, directory string, version string) ! {
	mut g := s.global
	if isnil(g) { return error('global_mcp_required') }
	root := os.real_path(directory)
	id := sha256.hexhash(root)
	g.mu.@lock()
	if id in g.sources {
		g.mu.unlock()
		return
	}
	binary := g.binary
	g.mu.unlock()
	project := host.Project{ name: os.file_name(root), workdir: root, config_path: os.join_path(root, 'vhttpd.toml'), source_workspace: true }
	access := host.new_scoped_development_access(g.access, project, host.DevelopmentApplication{}, binary, 1)
	call := host.DevelopmentCall{ tool: '_open_source_workspace', arguments: '{}', directory: directory, binary: binary, access: access, desktop_version: version }
	worker.development <- call
	result := <-call.reply
	if result.error { return error(result.value) }
	g.mu.@lock()
	defer { g.mu.unlock() }
	g.sources[id] = access
}

fn (g &GlobalTargets) overview() !string {
	return json.encode({
		'scope': json.Any('global')
		'host_id': json.Any(local_host_id)
		'binding_revision': json.Any(i64(g.access.selection().generation))
		'environments': json.decode[json.Any](json.encode(g.local_inventory()))!
		'source_workspaces': json.decode[json.Any](json.encode(g.source_inventory()))!
		'remote_discovery_tool': json.Any('targets_list')
		'workflow': json.Any('Pass environment_id and, for application operations, application_id on every call. Source workspaces use workspace_id. Remote tools use host_id or target_id from targets_list.')
	})
}

fn needs_local_application(name string, topic string) bool {
	return name.starts_with('files_') || name.starts_with('changes_')
		|| (name.starts_with('application_') && !name.starts_with('application_install_') && name != 'application_templates_list')
		|| (name == 'guidance_get' && topic == 'project')
}

fn global_without_target(name string, topic string) bool {
	return name in ['templates_list', 'application_templates_list']
		|| (name == 'guidance_get' && topic in ['workflow', 'pipeline', 'wechat-cloud-functions', 'codexbot', 'deploy', 'debug'])
}

fn (mut g GlobalTargets) management_scope(name string, a RelayArgs) !&host.DevelopmentAccess {
	if name in ['relay_create_prepare', 'relay_create_apply'] && a.workspace_id != '' {
		return g.resolve(LocalTargetArgs{ workspace_id: a.workspace_id, environment_id: a.local_environment_id, application_id: a.local_application_id }, false)
	}
	require_app := name.starts_with('takeover_') || name.starts_with('application_release_')
		|| name in ['relay_create_prepare', 'relay_create_apply']
	if a.local_environment_id != '' || a.local_application_id != '' || require_app || name.starts_with('runtime_package_select_') {
		return g.resolve(LocalTargetArgs{ environment_id: a.local_environment_id, application_id: a.local_application_id }, require_app)
	}
	if is_ordinary_relay_tool(name) && a.target_id == '' && name !in [
		'relay_connection_save_prepare', 'relay_connection_save_apply', 'relay_connection_delete_prepare',
		'relay_connection_delete_apply', 'relay_connection_probe', 'relay_operation_get',
		'shared_config_operation_get',
	] {
		return error('local_environment_id or remote target_id required')
	}
	return g.access
}

fn (inventory ManagementTargets) for_call(call RelayCall) !ManagementTargets {
	a := call.args
	mut host_id := a.host_id
	if is_lifecycle_tool(call.tool) || is_package_tool(call.tool) || call.tool in ['relay_status', 'relay_create_prepare', 'relay_create_apply', 'relay_revoke'] {
		return inventory
	}
	for id in [a.target_id, a.hub_target_id] {
		if id == '' { continue }
		profiles := inventory.profiles.filter(it.id == id)
		if profiles.len != 1 { return error('unknown_target: call targets_list') }
		if host_id != '' && host_id != profiles[0].server_id { return error('conflicting_hosts') }
		host_id = profiles[0].server_id
	}
	if call.tool in ['relay_operation_get', 'shared_config_operation_get'] {
		for state in inventory.server_states() {
			if state.mcp_relay_operations.any(it.operation_id == a.operation_id) {
				return ManagementTargets{ ...inventory, server: state }
			}
		}
	}
	server := if host_id == '' { host.ServerSnapshot{} } else { inventory.server_session(host_id) }
	return ManagementTargets{ ...inventory, server: server }
}

pub fn (s &Service) requested_runtime(current string) ?string {
	if isnil(s.global) { return none }
	g := s.global
	g.mu.@lock()
	defer { g.mu.unlock() }
	for _, access in g.scopes {
		binary := access.selection().binary
		if binary != '' && binary != current && binary != g.binary { return binary }
	}
	return none
}
