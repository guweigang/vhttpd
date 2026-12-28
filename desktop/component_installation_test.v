module main

import app_bundle
import app_meta
import app_variables
import host
import os
import ui

fn test_completed_installation_selects_new_application_once_and_preserves_manual_switches() {
	for remote in [false, true] {
		mut app := Workshop{
			environment_id: if remote { 'server' } else { '' }
			component_new: true
			component_name: 'testapi'
			component_target: @FILE
			component_sequence: 7
			component_action: 'install'
			component_operation_id: 'operation'
			workspace_application: 'hello'
			snapshot: host.Snapshot{component_result: host.OperationResult{sequence: 7, target: @FILE, action: 'install'}}
			server_snapshot: host.ServerSnapshot{deployments: [host.ApplicationDeploymentStatus{id: 'operation', phase: 'completed'}]}
		}
		app.apply_completed_component_selection()
		assert app.workspace_application == 'testapi'
		assert app.component_selection_applied
		assert app.handle_workspace_event('workspace_application_hello')
		for _ in 0 .. 100 { app.apply_completed_component_selection() }
		assert app.workspace_application == 'hello'
		_, _, tone := app.component_feedback()
		assert tone == 'good'
		app.reset_component_preview()
		assert !app.component_selection_applied
	}
}

fn test_pending_or_failed_installation_does_not_consume_automatic_selection() {
	mut app := Workshop{component_new: true, component_name: 'testapi', component_target: @FILE, component_sequence: 7, component_action: 'install', workspace_application: 'hello'}
	app.apply_completed_component_selection()
	assert app.workspace_application == 'hello' && !app.component_selection_applied
	app.snapshot = host.Snapshot{component_result: host.OperationResult{sequence: 7, target: @FILE, action: 'install', error: true}}
	app.apply_completed_component_selection()
	assert app.workspace_application == 'hello' && !app.component_selection_applied
	app.snapshot = host.Snapshot{component_result: host.OperationResult{sequence: 7, target: @FILE, action: 'install'}}
	app.apply_completed_component_selection()
	assert app.workspace_application == 'testapi' && app.component_selection_applied
}

fn component_action(element ui.Element, id string) bool {
	if element.id == id || element.action_id == id { return element.enabled }
	return element.children.any(component_action(it, id))
}

fn test_frontend_preview_choices_queue_the_selected_mode() ! {
	root := os.join_path(os.temp_dir(), 'workbench-preview-choice-${os.getpid()}')
	os.mkdir(root)!
	defer { os.rmdir_all(root) or {} }
	config := os.join_path(root, 'component.toml')
	os.write_file(config, '')!
	os.write_file(os.join_path(root, '.desktop-frontend-build.json'), '{"command":["npm","run","build"]}')!
	for route in ['component_build_prepare', 'component_prepare'] {
		mut app := Workshop{
			component_file: config
			component_name: 'studio'
			component_target: config
			component_installation_id: 'fixture'
			snapshot: host.Snapshot{project: config}
			worker: host.Worker{}
		}
		tree := ui.screen(workbench_colors.paper, component_installation_view(app, 488))
		assert component_action(tree, 'component_build_prepare')
		assert component_action(tree, 'component_prepare')
		assert app.handle_component_event(route)
		select {
			command := <-app.worker.commands {
				assert command.action == .preview_component
				assert command.build_frontend == (route == 'component_build_prepare')
			}
			else { assert false, 'preview did not queue the selected build mode' }
		}
	}
}

fn component_text(element ui.Element) string {
	mut text := element.text
	for child in element.children { text += '\n' + component_text(child) }
	return text
}

fn test_new_installation_does_not_reuse_server_messages_or_old_deployments() {
	for remote in [false, true] {
		app := Workshop{ environment_id: if remote { 'bullsoft' } else { '' }, snapshot: host.Snapshot{ message: '上次操作成功' }, server_snapshot: host.ServerSnapshot{ connected: true, message: '远端连接库已刷新。', deployments: [host.ApplicationDeploymentStatus{ id: 'old', phase: 'completed' }] } }
		root := ui.screen(workbench_colors.paper, component_installation_view(app, 488))
		text := component_text(root)
		assert !component_action(root, 'component_message')
		assert !text.contains('操作状态')
		assert !text.contains('配置已生效')
		assert !text.contains('远端连接库已刷新')
	}
}

fn test_installation_feedback_is_bound_to_its_operation() {
	mut app := Workshop{ environment_id: 'bullsoft', component_target: 'bodytest', component_sequence: 7, component_action: 'preview', component_file: '/fixture/component.toml', component_name: 'demo', component_prepared_file: '/fixture/component.toml', component_prepared_name: 'demo', server_snapshot: host.ServerSnapshot{ deployment_preview: host.ApplicationDeploymentPreview{ id: 'preview' }, connected: true, message: '远端连接库已刷新', component_result: host.OperationResult{ sequence: 7, target: 'bodytest', action: 'preview', preview_id: 'preview' } } }
	title, message, _ := app.component_feedback()
	assert title == '预览检查通过'
	assert message.contains('尚未安装')
	app.component_action = 'install'
	app.component_operation_id = 'current'
	app.server_snapshot = host.ServerSnapshot{
		...app.server_snapshot
		deployments: [
			host.ApplicationDeploymentStatus{ id: 'old', phase: 'failed' },
			host.ApplicationDeploymentStatus{ id: 'current', phase: 'completed' },
		]
	}
	installed, detail, tone := app.component_feedback()
	assert installed.contains('成功') && detail.contains('本次') && tone == 'good'
	app.reset_component_preview()
	_, empty, _ := app.component_feedback()
	assert empty == ''
}

fn test_installation_target_can_use_the_live_server_inventory() {
	app := Workshop{ environment_id: 'bullsoft', component_target: 'bodytest', server_snapshot: host.ServerSnapshot{ projects: [host.RemoteProfile{ id: 'bodytest', name: 'bodytest' }] } }
	text := component_text(ui.screen(workbench_colors.paper, component_installation_view(app, 488)))
	assert text.contains('/ bodytest')
}

fn test_component_installation_preview_and_layout_are_bound_to_source() ! {
	for remote in [false, true] {
		preview := host.ApplicationDeploymentPreview{
			id:    'fixture-preview'
			missing_variables: ['TOKEN']
			files: [
				app_bundle.FileView{ path: 'apps/demo/main.mjs', action: 'add' },
				app_bundle.FileView{ path: 'vhttpd.toml', action: 'replace' },
			]
		}
		mut app := Workshop{ environment_id: if remote { 'server' } else { '' }, component_file: '/fixture/component.toml', component_name: 'demo', component_prepared_file: '/fixture/component.toml', component_prepared_name: 'demo', component_target: @FILE, component_sequence: 7, component_action: 'preview', snapshot: host.Snapshot{ component_preview: preview, component_result: host.OperationResult{ sequence: 7, target: @FILE, action: 'preview', preview_id: preview.id } }, server_snapshot: host.ServerSnapshot{ connected: true, deployment_preview: preview, component_result: host.OperationResult{ sequence: 7, target: @FILE, action: 'preview', preview_id: preview.id } } }
		assert !component_action(ui.screen(workbench_colors.paper, component_installation_view(app, 488)), 'component_commit')
		app.component_variable_values['TOKEN'] = 'fixture-value'
		for width in [488.0, 708.0] {
			root := ui.screen(workbench_colors.paper, component_installation_view(app, width))
			ui.validate_element_tree(root)!
			assert component_action(root, 'component_commit')
		}
		app.component_preview_before = preview.id
		assert !component_action(ui.screen(workbench_colors.paper, component_installation_view(app, 488)), 'component_commit')
		app.component_preview_before = ''
		if remote {
			app.server_snapshot = host.ServerSnapshot{...app.server_snapshot,deployment_preview:host.ApplicationDeploymentPreview{id:'unrelated-preview'}}
			assert !component_action(ui.screen(workbench_colors.paper,component_installation_view(app,488)),'component_commit')
			app.server_snapshot = host.ServerSnapshot{...app.server_snapshot,deployment_preview:preview}
		}
		app.reset_component_preview()
		assert app.component_variable_values.len == 0
		app.component_name = 'another-app'
		assert !component_action(ui.screen(workbench_colors.paper, component_installation_view(app, 488)), 'component_commit')
	}
}

fn test_stopped_environment_still_offers_independent_install() ! {
	mut app := Workshop{ projects: [host.Project{ name: 'empty', config_path: '/fixture/vhttpd.toml' }], workspace_page: .applications }
	root := ui.screen(workbench_colors.paper, runtime_workspace_view(mut app, 488, 740))
	ui.validate_element_tree(root)!
	assert component_action(root, 'component_open')
}

fn test_new_application_form_uses_templates_instead_of_source_picker() ! {
 for remote in [false,true] {
  app:=Workshop{component_target:@FILE,component_new:true,component_name:'demo',component_port:'0',component_template:'vjsx-http',environment_id:if remote {'server'} else {''}}
  root:=ui.screen(workbench_colors.paper,component_installation_view(app,510))
  ui.validate_element_tree(root)!
  assert component_action(root,'component_prepare')
  assert component_action(root,'component_template_http')
  assert !component_action(root,'component_choose')
  assert component_text(root).contains('新建应用')
 }
}

fn test_missing_runtime_configuration_blocks_install_and_offers_recovery() ! {
	project := host.Project{name:'missing',config_path:'/fixture/removed-environment/vhttpd.toml'}
	mut app := Workshop{projects:[project],snapshot:host.Snapshot{project:project.config_path,workspace:host.RuntimeWorkspace{from_configuration:true,error:'missing target'}}}
	workspace := ui.screen(workbench_colors.paper,runtime_workspace_view(mut app,488,740))
	ui.validate_element_tree(workspace)!
	assert component_action(workspace,'missing_config_import')
	assert component_action(workspace,'missing_config_new')
	assert component_action(workspace,'workspace_remove_environment')
	assert !component_action(workspace,'component_open')
	app.handle_component_event('application_new_open')
	app.component_name = 'new-app'
	form := ui.screen(workbench_colors.paper,component_installation_view(&app,488))
	assert !component_action(form,'component_prepare')
	assert component_text(form).contains('目标配置文件缺失')
	app.handle_component_event('component_prepare')
	assert app.component_sequence == 0 && app.component_file == ''
	assert app.component_error == host.component_target_missing
}

fn test_local_application_deploy_keeps_source_and_guides_target_connection() ! {
	server := host.RemoteServer{id: 'a'.repeat(24), name: 'Production', ssh_host: 'prod.example'}
	another := host.RemoteServer{id: 'b'.repeat(24), name: 'Test', ssh_host: 'test.example'}
	profile := host.RemoteProfile{
		id: 'c'.repeat(24), server_id: server.id, name: 'blue', config_path: '/srv/vhttpd/instances/blue/vhttpd.toml', runtime_id: 'legacy'
	}
	mut app := Workshop{
		show_component_install: true
		component_deploy: true
		component_file: '/local/source/component.toml'
		component_deploy_source: host.Project{workdir: '/local/source', config_path: '/local/source/component.toml'}
		component_deploy_app_id: 'fixture-app-id'
		server_worker: host.ServerWorker{}
		component_name: 'demo'
		workspace_application: 'demo'
		remote_servers: [server, another]
	}
	assert app.handle_component_event('component_deploy_server_' + server.id)
	assert app.environment_id == ''
	assert app.workspace_application == 'demo'
	assert app.component_deploy_connection_active()
	for width in [488.0, 708.0] {
		rows := component_installation_view(app, width)
		main_page := ui.screen(workbench_colors.paper, rows)
		assert component_action(main_page, 'component_deploy_connect')
		assert !component_action(main_page, 'server_connect')
		modal := component_deploy_connection_view(app, ui.rect(0, 0, width, 660))!
		mut children := rows.clone()
		children << modal
		tree := ui.screen(workbench_colors.paper, children)
		ui.validate_element_tree(tree)!
		assert component_action(tree, 'server_connect')
		assert focus_targets(tree).any(it.id == 'server_connect')
		assert !focus_targets(tree).any(it.id == 'component_close')
	}
	app.server_snapshot = host.ServerSnapshot{
		server_id: server.id, server: server, host_key: host.RemoteHostKey{id: 'fingerprint'}
	}
	modal := component_deploy_connection_view(app, ui.rect(0, 0, 760, 660))!
	assert component_action(ui.screen(workbench_colors.paper, [modal]), 'server_trust')
	app.server_snapshot = host.ServerSnapshot{server_id: server.id, server: server, error: true}
	app.sync_component_deploy_connection()
	assert app.component_deploy_connection_active()
	app.server_snapshot = host.ServerSnapshot{
		server_id: server.id, server: server, connected: true, root: '/srv/vhttpd', projects: [profile]
	}
	// Match the server worker, which caches connected sessions before switching hosts.
	app.remember_server_session(server.id, app.server_snapshot)
	app.sync_component_deploy_connection()
	assert !app.component_deploy_connection_active()
	assert app.handle_component_event('component_deploy_target_' + profile.id)
	assert app.component_target == profile.id
	assert component_action(ui.screen(workbench_colors.paper, component_installation_view(app, 488)), 'component_prepare')
	app.component_variable_values['TOKEN'] = 'stale-draft'
	assert app.handle_component_event('component_deploy_server_' + another.id)
	assert app.component_target == ''
	assert app.component_variable_values.len == 0
	assert app.component_file == '/local/source/component.toml'
	assert !app.component_deploy_connected()
	assert app.component_deploy_connection_active()
	app.remote_password = 'session-fixture'
	app.close_component_deploy_connection()
	assert !app.component_deploy_connection_active()
	assert app.remote_password == ''

	assert app.handle_component_event('component_deploy_server_' + server.id)
	assert app.handle_component_event('component_deploy_target_' + profile.id)
	assert app.handle_component_event('component_prepare')
	select {
		command := <-app.server_worker.commands {
			assert command.action == .prepare_deploy
			assert command.server.id == server.id
			assert command.project_id == profile.id
			assert command.resolve_target_installation
			assert command.deployment_source_app_id == 'fixture-app-id'
			assert command.local_project.config_path == '/local/source/component.toml'
		}
		else { assert false, 'deployment did not queue a remote preview' }
	}

}

fn test_credential_profile_editor_filters_by_type_and_requires_complete_pair() ! {
	catalog := app_variables.Catalog{
		templates: app_meta.Manifest{}.templates()!
		requirements: {'storage': app_meta.CredentialRequirement{kind: 'aliyun', required: true}}
		profiles: [
			app_variables.ProfileInfo{id: 'ali-prod', kind: 'aliyun'},
			app_variables.ProfileInfo{id: 'cf-prod', kind: 'cloudflare'},
		]
		bindings: {'storage': 'ali-prod'}
	}
	mut app := Workshop{workspace_page: .variables}
	app.variable_editor.profiles.active = true
	app.variable_editor.profiles.receive(catalog, 'profile_list')
	assert app.variable_editor.profiles.alias == 'storage'
	assert app.variable_editor.profiles.selected == 'ali-prod'
	assert app.handle_profile_event('profile_new')
	app.variable_editor.profiles.id = 'ali-test'
	app.variable_editor.profiles.fields['accessKeyId'] = 'test'
	for complete in [false, true] {
		if complete { app.variable_editor.profiles.fields['accessKeySecret'] = 'test' }
		mut rows := profile_view(app.variable_editor, 488)
		assert !component_action(ui.screen(workbench_colors.paper,rows), 'profile_edit')
		rows << profile_dialog(app.variable_editor,ui.rect(0,0,954,650))!
		tree := ui.screen(workbench_colors.paper, rows)
		assert !focus_targets(tree).any(it.id=='profile_refresh')
		ui.validate_element_tree(tree)!
		assert component_action(tree, 'profile_save') == complete
	}
	assert app.handle_profile_event('profile_cancel')
	assert app.variable_editor.profiles.fields.len == 0
	assert app.variable_editor.profiles.change('profile_bind').value == 'ali-prod'
}

fn test_profile_modal_creates_and_binds_without_leaving_variables() ! {
	id := app_meta.new_id()!
	root := os.join_path(os.temp_dir(), 'workbench-modal-' + id)
	os.mkdir_all(root)!
	defer { os.rmdir_all(root) or {} }
	path := os.join_path(root, 'vhttpd.toml')
	os.write_file(path, '[engines.site]\nkind="vjsx"\nentry="main.mts"\n')!
	os.write_file(os.join_path(root,'app.json'), '{"schema_version":1,"id":"' + id + '","name":"site","version":"1.0.0","entry":"vhttpd.toml","credentials":{"storage":{"type":"aliyun","required":true}}}')!
	mut app := Workshop{
		workspace_page: .variables
		projects: [host.Project{config_path:path}]
		variable_editor: ApplicationVariableEditor{
			application: host.RuntimeApplication{
				id: 'site'
				engines: [host.ApplicationItem{id:'site',kind:'vjsx'}]
				identity: app_bundle.ApplicationIdentity{app_id:id}
			}
		}
	}
	assert app.handle_profile_event('profile_open')
	assert app.variable_editor.profiles.alias == 'storage'
	for width in [488.0,708.0] {
		tree := ui.screen(workbench_colors.paper, application_variables_view(&app,width))
		ui.validate_element_tree(tree)!
		assert component_action(tree,'profile_new')
		assert !component_action(tree,'profile_select')
		assert !component_action(tree,'profile_bind')
	}
	assert app.handle_profile_event('profile_new')
	app.variable_editor.profiles.id = 'ali-test'
	app.variable_editor.profiles.fields = {'accessKeyId':'demo','accessKeySecret':'dummy'}
	assert app.handle_profile_event('profile_save')
	assert !app.variable_editor.profiles.editing
	assert app.variable_editor.profiles.catalog.bindings['storage'] == 'ali-test'
	assert app.variable_editor.profiles.fields.len == 0
	assert app.handle_profile_event('profile_variables')
	assert !app.variable_editor.profiles.active
	app.workspace_page = .environment
	assert app.handle_profile_event('profile_environment')
	assert app.handle_profile_event('profile_new')
	assert app.variable_editor.profiles.editing
	dialog := profile_dialog(app.variable_editor,ui.rect(0,0,954,650))!
	assert component_action(dialog,'profile_type')
	assert app.handle_profile_event('profile_cancel')
	assert app.variable_editor.profiles.selected == 'ali-test'
}

fn test_builtin_instance_uses_shared_application_editor_and_environment_inventory() ! {
	mut app:=Workshop{component_new:true,show_component_install:true,component_target:@FILE,component_name:'gateway-prod',component_template:'gateway',component_gateway:host.Gateway{routes:[app_bundle.GatewayRoute{}]}}
	app.snapshot=host.Snapshot{workspace:host.RuntimeWorkspace{applications:[host.RuntimeApplication{id:'site',listeners:[
		host.ApplicationListener{id:'site',protocol:'http',host:'127.0.0.1',port:9090},
		host.ApplicationListener{id:'api',protocol:'http',transport:'internal'},
		host.ApplicationListener{id:'admin',protocol:'http',host:'127.0.0.1',port:9091,control:true}
	],pipelines:[host.ApplicationPipeline{ingress:'listener:site'},host.ApplicationPipeline{ingress:'listener:api'},host.ApplicationPipeline{ingress:'listener:admin'}]}]}}
	assert app.gateway_choices() == {'site · site :9090': 'site', 'site · api · internal': 'api'}
	app.component_gateway.zone = 'example.test'
	app.component_gateway.routes[0] = app_bundle.GatewayRoute{domain:'example.test',target:host.gateway_welcome_target}
	assert app.handle_component_event('component_gateway_add')
	assert app.gateway_draft.open && app.component_gateway.routes.len == 1
	app.gateway_draft.route.domain = 'api.example.test'
	app.route_event('route_save')
	assert !app.gateway_draft.open && app.component_gateway.routes.len==2
	for width in [488.0,708.0] {
		tree:=ui.screen(workbench_colors.paper,component_installation_view(&app,width))
		ui.validate_element_tree(tree)!
		assert component_action(tree,'component_template_gateway')
		assert component_action(tree,'component_dns_zone')
		assert component_action(tree,'component_dns_provider')
		assert component_action(tree,'component_dns_resolver')
		assert component_action(tree,'component_dns_propagation')
		assert component_action(tree,'component_gateway_edit_0')
		assert component_action(tree,'component_gateway_append_1')
		assert !component_action(tree,'route_domain')
	}
	app.component_gateway.routes[1].external=true
	app.component_new=false
	app.gateway_editor=app_bundle.GatewayView{revision:"test",zone:'example.test',port:443}
	app.component_installation_id='installation'
	edit_tree:=ui.screen(workbench_colors.paper,component_installation_view(&app,488))
	ui.validate_element_tree(edit_tree)!
	assert component_action(edit_tree,'component_gateway_edit_1')
	assert app.handle_component_event('component_gateway_edit_1')
	dialog := gateway_dialog(&app,ui.rect(0,0,954,650))!
	ui.validate_element_tree(dialog)!
	for field in ['route_domain','route_path','route_exact','route_target','route_upstream','route_timeout','route_ws','route_remove','route_cancel','route_save'] {
		assert component_action(dialog,field)
	}
	app.route_event('route_cancel')
	assert !component_action(edit_tree,'component_file')
	assert !component_action(edit_tree,'component_name')
	app.show_component_install=false
	app.workspace_page=.environment
	app.handle_profile_event('profile_environment')
	env:=ui.screen(workbench_colors.paper,application_variables_view(&app,708))
	assert !component_action(env,'profile_acme')
	assert !component_action(env,'profile_bind')
}
