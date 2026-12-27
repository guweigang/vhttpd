module main

import app_bundle
import app_meta
import host
import json2 as json

fn test_remote_gateway_edits_installed_routes_without_a_source_binding() ! {
	identity := app_bundle.ApplicationIdentity{ app_id: app_meta.new_id()!, installation_id: app_meta.new_id()!, component: 'gateway', entry: 'component.toml' }
	view := app_bundle.GatewayView{
		name:     'gateway'
		zone:     'example.test'
		port:     443
		revision: 'a'.repeat(64)
		migrate:  true
		routes:   [app_bundle.GatewayRoute{ domain: 'example.test', target: 'site' }]
	}
	application := host.RuntimeApplication{
		id:            'builtin:gateway'
		builtin_entry: 'builtin:acme'
		engines:       [host.ApplicationItem{ id: 'gateway', kind: 'vjsx' }]
		pipelines:     [host.ApplicationPipeline{ id: 'gateway.route1', egress: 'listener:site' }]
		identity:      identity
		gateway:       view
	}
	mut app := Workshop{
		workspace_page:  .applications
		environment_id:  'server'
		remote_id:       'remote'
		remote_profiles: [host.RemoteProfile{ id: 'remote', config_path: '/remote/vhttpd.toml' }]
		remote_snapshot: host.RemoteSnapshot{ workspace: host.RuntimeWorkspace{ known: true, applications: [json.decode[host.RuntimeApplication](json.encode(application))!] } }
	}
	assert app.handle_workspace_event('workspace_gateway_builtin:gateway')
	assert app.show_component_install && app.component_file == ''
	assert app.component_target == 'remote'
	assert app.component_installation_id == identity.installation_id
	assert app.gateway_diff().len == 1
	app.component_gateway.routes[0].domain = 'new.example.test'
	assert app.gateway_diff().len == 3
	assert app.gateway_editor.routes[0].domain == 'example.test'
	change := app.gateway_change_project()
	assert change.workdir == '' && change.gateway_change.revision == view.revision
	assert change.gateway_change.app_id == identity.app_id
	assert change.gateway_change.routes[0].domain == 'new.example.test'
	assert app.component_sequence == 0
}

fn test_grouped_gateway_draft_preserves_indices_and_invalidates_only_on_change() {
	proxy := app_bundle.GatewayRoute{
		domain: 'mail.example.test'
		path: '/manage'
		site: 'mail'
		external: true
		exact: true
		http_only: true
		target: 'http://127.0.0.1:8080'
	}
	original := [proxy, app_bundle.GatewayRoute{ domain:'example.test', target:host.gateway_welcome_target },
		app_bundle.GatewayRoute{ ...proxy, path:'/' }]
	mut app := Workshop{
		component_sequence: 12
		component_gateway: host.Gateway{ zone:'example.test', routes:original.clone() }
	}
	groups := gateway_groups(original)
	assert groups.len == 2
	assert groups['mail.example.test'] == [0,2]
	app.gateway_event('component_gateway_edit_2')
	app.gateway_draft.route.path = '/changed'
	app.route_event('route_cancel')
	assert app.component_gateway.routes == original
	assert app.component_sequence == 12
	app.gateway_event('component_gateway_append_0')
	assert app.gateway_draft.index == -1
	assert app.gateway_draft.route.domain == proxy.domain
	app.gateway_draft.route.path = '/manage'
	app.route_event('route_save')
	assert app.gateway_draft.open && app.gateway_draft.message != ''
	assert app.component_gateway.routes == original
	assert app.component_sequence == 12
	app.gateway_draft.route.path = '/another'
	app.route_event('route_save')
	assert !app.gateway_draft.open
	assert app.component_sequence == 0
	assert app.component_gateway.routes[3] == app_bundle.GatewayRoute{ ...proxy, path:'/another' }
	app.gateway_event('component_gateway_edit_2')
	app.gateway_draft.route.path = '/new'
	app.route_event('route_save')
	assert app.component_gateway.routes[2].path == '/new'
	assert app.component_gateway.routes[..2] == original[..2]
	app.gateway_event('component_gateway_edit_3')
	app.route_event('route_remove')
	assert app.component_gateway.routes.len == 3
}
