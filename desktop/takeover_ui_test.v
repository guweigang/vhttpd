module main

import app_meta
import config
import host
import json2 as json
import os
import time
import ui

fn takeover_test_fixture() !(Workshop, string, []host.ApplicationBinding) {
	root := os.join_path(os.real_path(os.temp_dir()), 'takeover-scope-${os.getpid()}-${time.sys_mono_now()}')
	os.mkdir_all(root)!
	os.setenv('VHTTPD_DESKTOP_DATA_DIR', root + '/data', true)
	alpha := host.create_application_source('alpha', 'vjsx-http', 0)!
	beta := host.create_application_source('beta', 'vjsx-http', 0)!
	meta_a := app_meta.read(alpha.workdir)!
	meta_b := app_meta.read(beta.workdir)!
	project := host.create_project(host.CreateProjectOptions{ name: 'multi-app', parent_dir: root, template: 'environment' })!
	mut manager := host.new_manager()
	manager.select_project(project)!
	for source in [alpha, beta] {
		manager.preview_component(source, source.name)!
		manager.install_component(manager.snapshot().component_preview.id, '')!
	}
	manager.select_project(project)!
	bindings := [
		host.ApplicationBinding{ app_id: meta_a.id, installation_id: app_meta.new_id()!, component: 'alpha', server_id: 'host-a', environment_id: 'env-a', config_path: '/remote/a/vhttpd.toml', source: alpha, engines: ['alpha'], phase: 'installed' },
		host.ApplicationBinding{ app_id: meta_a.id, installation_id: app_meta.new_id()!, component: 'alpha', server_id: 'host-b', environment_id: 'env-b', config_path: '/remote/b/vhttpd.toml', source: alpha, engines: ['alpha'], phase: 'installed' },
		host.ApplicationBinding{ app_id: meta_b.id, installation_id: app_meta.new_id()!, component: 'alpha', server_id: 'host-a', environment_id: 'env-a', config_path: '/remote/a/vhttpd.toml', source: beta, engines: ['beta'], phase: 'installed' },
	]
	os.write_file(root + '/data/application-bindings.json', json.encode(bindings))!
	return Workshop{ projects: [project], workspace_page: .applications, workspace_application: 'alpha', snapshot: manager.snapshot() }, root, bindings
}

fn restore_takeover_fixture(root string, previous ?string) {
	if value := previous {
		os.setenv('VHTTPD_DESKTOP_DATA_DIR', value, true)
	} else {
		os.unsetenv('VHTTPD_DESKTOP_DATA_DIR')
	}
	os.rmdir_all(root) or {}
}

fn test_takeover_and_relay_logs_have_valid_trees_in_both_states() ! {
	for active in [false, true] {
		app := Workshop{ takeover_relay: 'edge', snapshot: host.Snapshot{ phase: .running, takeover_relay_id: 'edge', takeover_status: host.TakeoverStatus{ known: true, active: active } } }
		for width in [488.0, 708.0] {
			ui.validate_element_tree(ui.screen(workbench_colors.paper, takeover_view(&app, width)))!
			ui.validate_element_tree(ui.screen(workbench_colors.paper, relay_monitor_view(&app, width)))!
		}
	}
}

fn test_takeover_entry_scopes_targets_to_selected_application_and_stays_available_when_stopped() ! {
	previous := os.getenv_opt('VHTTPD_DESKTOP_DATA_DIR')
	mut app, root, bindings := takeover_test_fixture()!
	defer { restore_takeover_fixture(root, previous) }
	for width in [488.0, 708.0] {
		tree := ui.screen(workbench_colors.paper, runtime_workspace_view(mut app, width, 740))
		ui.validate_element_tree(tree)!
		assert menu_button_enabled(tree, 'takeover_open')
	}
	assert app.handle_takeover_event('takeover_open')
	assert app.show_takeover && app.sequence == 0
	assert app.takeover_application_id == 'alpha'
	assert app.takeover_targets().map(it.binding.installation_id) == bindings[..2].map(it.installation_id)
	assert app.selected_takeover_target().binding.installation_id == ''
	form := ui.screen(workbench_colors.paper, takeover_view(&app, 488))
	ui.validate_element_tree(form)!
	assert menu_button_enabled(form, 'takeover_runtime_start')
	assert !menu_button_enabled(form, 'takeover_start')
	assert !menu_button_enabled(form, 'takeover_status')
 assert !takeover_test_text(form).contains('项目中已配置的 Relay ID')
 assert !menu_button_enabled(form,'takeover_prepare')
	assert app.takeover_targets().map(it.label).join(' ').contains('host-a / env-a')
	assert app.takeover_targets().map(it.label).join(' ').contains('host-b / env-b')
	// A single installation is selected automatically; no dropdown is needed.
	os.write_file(root + '/data/application-bindings.json', json.encode([bindings[0], bindings[2]]))!
	app.handle_takeover_event('takeover_open')
	assert app.selected_takeover_target().key() == bindings[0].installation_id + '/alpha'
	assert app.takeover_binding_id == app.selected_takeover_target().key()
	single := ui.screen(workbench_colors.paper, takeover_view(&app, 488))
	assert !takeover_test_text(single).contains('选择远端安装')
	assert takeover_test_text(single).contains('multi-app / alpha')
	assert takeover_test_text(single).contains('执行器：alpha')
}

fn test_active_takeover_cannot_be_switched_or_stopped_from_another_app() ! {
	previous := os.getenv_opt('VHTTPD_DESKTOP_DATA_DIR')
	mut app, root, bindings := takeover_test_fixture()!
	defer { restore_takeover_fixture(root, previous) }
	os.write_file(root + '/data/application-bindings.json', json.encode([bindings[0], bindings[2]]))!
	app.handle_takeover_event('takeover_open')
	app.takeover_relay = 'edge'
	app.snapshot = host.Snapshot{ ...app.snapshot, phase: .running, takeover_relay_id: 'edge', takeover_status: host.TakeoverStatus{ known: true, active: true, application_id: bindings[0].app_id, installation_id: bindings[0].installation_id } }
	app.workspace_application = 'beta'
	app.handle_takeover_event('takeover_open')
	assert app.takeover_application_id == 'alpha'
	assert app.notice.contains('先结束当前接管')
	// An active foreign lease must not enable the End action for alpha.
	app.notice = ''
	app.snapshot = host.Snapshot{ ...app.snapshot, takeover_status: host.TakeoverStatus{ known: true, active: true, application_id: bindings[2].app_id, installation_id: bindings[2].installation_id } }
	foreign := ui.screen(workbench_colors.paper, takeover_view(&app, 488))
	assert !menu_button_enabled(foreign, 'takeover_stop')
	assert takeover_test_text(foreign).contains('其他应用接管')
	app.handle_takeover_event('takeover_stop')
	assert app.sequence == 0
	assert app.notice.contains('不属于所选应用')
	// Opening the actual owner resolves the foreign-lease view, rather than trapping the user.
	app.handle_takeover_event('takeover_open')
	assert app.takeover_application_id == 'beta'
	assert app.selected_takeover_target().binding.installation_id == bindings[2].installation_id
	assert menu_button_enabled(ui.screen(workbench_colors.paper, takeover_view(&app, 488)), 'takeover_stop')
}

fn test_stale_application_context_and_missing_binding_never_queue_takeover_mutations() ! {
	previous := os.getenv_opt('VHTTPD_DESKTOP_DATA_DIR')
	mut app, root, _ := takeover_test_fixture()!
	defer { restore_takeover_fixture(root, previous) }
	app.handle_takeover_event('takeover_open')
	// Multiple remote installations require an explicit choice.
	for action in ['takeover_start', 'takeover_prepare'] {
		app.handle_takeover_event(action)
		assert app.sequence == 0
	}
	app.takeover_application_uuid = 'changed-identity'
	app.handle_takeover_event('takeover_start')
	assert app.sequence == 0 && app.notice.contains('身份已变化')
}

fn takeover_test_text(element ui.Element) string {
	mut out := element.text
	for child in element.children { out += '\n' + takeover_test_text(child) }
	return out
}

fn takeover_test_has_id(element ui.Element, id string) bool {
	if element.id == id { return true }
	return element.children.any(takeover_test_has_id(it, id))
}

fn test_auto_takeover_can_start_stopped_environment_without_manual_relay_input() ! {
 previous := os.getenv_opt('VHTTPD_DESKTOP_DATA_DIR')
 mut app, root, bindings := takeover_test_fixture()!
 defer {restore_takeover_fixture(root,previous)}
 os.write_file(root+'/data/application-bindings.json',json.encode([bindings[0]]))!
 os.write_file(bindings[0].source.workdir+'/takeover.json', '{"open_app_id":"fixture"}')!
 app.handle_takeover_event('takeover_open')
 assert app.selected_takeover_target().open_app_id == 'fixture'
 app.takeover_account='fixture-account'
 tree := ui.screen(workbench_colors.paper,takeover_view(&app,488))
 ui.validate_element_tree(tree)!
 assert menu_button_enabled(tree,'takeover_start')
 assert !takeover_test_text(tree).contains('配置接收入口…')
 assert !takeover_test_has_id(tree,'takeover_app_id')
 assert takeover_test_text(tree).contains('fixture')
 app.takeover_auto_sequence=1
 app.sequence=1
 app.takeover_progress='正在准备自动接管…'
 busy := ui.screen(workbench_colors.paper,takeover_view(&app,488))
 assert !menu_button_enabled(busy,'takeover_start')
 assert !menu_button_enabled(busy,'takeover_close')
 assert takeover_test_text(busy).contains('正在准备自动接管')
}

fn test_database_relay_has_direct_entry_and_can_be_managed_without_a_takeover_account() ! {
	previous := os.getenv_opt('VHTTPD_DESKTOP_DATA_DIR')
	mut app, root, bindings := takeover_test_fixture()!
	defer { restore_takeover_fixture(root, previous) }
	os.write_file(root + '/data/application-bindings.json', json.encode([bindings[0]]))!
	config_path := app.projects[0].config_path
	sources := config.runtime_config_sources(config_path)!.filter('alpha' in it.engine_ids)
	assert sources.len == 1
	component := sources[0].path
	value := os.read_file(component)!
	os.write_file(component, value.replace('[engines.alpha]', '[engines.alpha]\nresources=["resource:db/chosen"]') + '\n[resources.db.chosen]\nkind="mysql"\n')!
	for width in [488.0, 708.0] {
		overview := ui.screen(workbench_colors.paper, relay_overview_view(&app, width, false))
		ui.validate_element_tree(overview)!
		assert menu_button_enabled(overview, 'takeover_database_open')
	}
	assert app.handle_takeover_event('takeover_database_open')
	assert app.show_takeover && app.show_database_relay
	assert app.takeover_account == ''
	page := ui.screen(workbench_colors.paper, takeover_view(&app, 488))
	ui.validate_element_tree(page)!
	assert menu_button_enabled(page, 'takeover_database_start')
	assert !takeover_test_has_id(page, 'takeover_account')
	app.snapshot = host.Snapshot{ ...app.snapshot, phase: .running, database_relay_installation: bindings[0].installation_id, database_relay_resources: ['db/chosen'], database_relay_ready: true }
	active := ui.screen(workbench_colors.paper, takeover_view(&app, 488))
	ui.validate_element_tree(active)!
	assert menu_button_enabled(active, 'takeover_database_stop')
	assert menu_button_enabled(active, 'takeover_database_start')
}
