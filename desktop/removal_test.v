module main

import app_bundle
import host
import ui2

fn removal_element(root ui2.Element, id string) ?ui2.Element {
	if root.id == id { return root }
	for child in root.children { if found := removal_element(child, id) { return found } }
	return none
}

fn test_uninstall_requires_identity_and_is_disabled_during_an_operation() {
	mut app := Workshop{ projects: [host.Project{ name: 'QA', config_path: '/fixture/vhttpd.toml' }] }
	mut application := host.RuntimeApplication{ id: 'hello', listeners: [host.ApplicationListener{ id: 'hello', port: 8080 }], identity: app_bundle.ApplicationIdentity{ installation_id: 'fixture-installation' } }
	for width in [488.0, 708.0] {
		root := ui2.screen(workbench_colors.paper, workspace_applications_view(app, host.RuntimeWorkspace{ known: true, applications: [application] }, width, 730, false))
		button := removal_element(root, 'workspace_uninstall_hello') or { panic('Missing uninstall entry') }
		assert button.enabled
	}
	app.removal_sequence = 1
	busy := ui2.screen(workbench_colors.paper, workspace_applications_view(app, host.RuntimeWorkspace{ known: true, applications: [application] }, 488, 730, false))
	assert !(removal_element(busy, 'workspace_uninstall_hello') or { panic('Missing busy entry') }).enabled
	app.removal_sequence = 0
	application = host.RuntimeApplication{ ...application, identity: app_bundle.ApplicationIdentity{} }
	legacy := ui2.screen(workbench_colors.paper, workspace_applications_view(app, host.RuntimeWorkspace{ known: true, applications: [application] }, 488, 730, false))
	assert !(removal_element(legacy, 'workspace_uninstall_hello') or { panic('Missing legacy entry') }).enabled
}

fn test_local_default_package_has_no_enabled_remove_action() {
	app := Workshop{ binary: '/fixture/current/vhttpd', local_packages: [
		host.InstalledRuntime{ id: 'current', path: '/fixture/current/vhttpd' },
		host.InstalledRuntime{ id: 'unused', path: '/fixture/unused/vhttpd' },
	] }
	root := ui2.screen(workbench_colors.paper, runtime_local_view(app, 488))
	assert !(removal_element(root, 'remove_local_runtime_current') or { panic('Missing default package') }).enabled
	assert (removal_element(root, 'remove_local_runtime_unused') or { panic('Missing unused package') }).enabled
}

fn test_remote_environment_removal_failure_clears_progress_and_keeps_the_selected_environment() {
	mut app := Workshop{environment_id: 'fixture-host', remote_id: 'fixture-environment', removal_remote: true,
		removal_sequence: 4, removal_action: 'remove_environment', removal_target: 'fixture-environment',
		remote_message: 'running removal', notice: 'running removal',
		server_snapshot: host.ServerSnapshot{component_result: host.OperationResult{
			sequence: 4, action: 'remove_environment', error: true, message: '归档失败。'
		}}}
	app.poll_removal()
	assert app.removal_sequence == 0 && !app.removal_busy()
	assert app.remote_id == 'fixture-environment' && app.environment_id == 'fixture-host'
	assert app.notice == '' && app.remote_message == '归档失败。'
}
