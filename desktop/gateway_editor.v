module main

import app_bundle
import host
import ui

fn (mut app Workshop) open_gateway_editor(id string) ! {
	for application in app.workspace_data().applications {
		if application.id != id || !is_gateway_application(application) { continue }
		identity := application.identity
		if identity.installation_id == '' || identity.app_id == '' || application.identity_error != '' {
			return error('application_binding_missing')
		}
		view := if app.environment_id == '' {
			app_bundle.gateway_snapshot(app.workspace_config_path(), identity)!
		} else {
			if application.gateway.name == '' {
				return error('请先升级远端运行包，再重新连接以读取网关路由。')
			}
			application.gateway
		}
		if view.revision == '' || view.routes.len == 0 {
			return error('远端未返回可用的路由快照。请检查运行包是否支持当前配置，以及安装清单是否与配置一致。')
		}
		app.handle_component_event('component_open')
		app.component_installation_id = identity.installation_id
		app.component_name = identity.component
		app.gateway_editor = view
		app.gateway_app_id = identity.app_id
		app.component_gateway.routes = view.routes.clone()
		app.component_gateway.zone = view.zone
		return
	}
	return error('当前网关已不可用，请重新选择应用。')
}

fn (app &Workshop) gateway_change_project() host.Project {
	return host.Project{
		gateway_change: app_bundle.GatewayChange{
			match_options: true
			timeout_options: true
			app_id:   app.gateway_app_id
			revision: app.gateway_editor.revision
			routes:   app.component_gateway.routes.clone()
		}
	}
}

fn gateway_route_label(route app_bundle.GatewayRoute) string {
	target := if route.external {
		'Proxy → ' + route.target + if route.read_timeout_ms > 0 { ' · ' + ui_text('读取超时') + ' ' + timeout_seconds(route.read_timeout_ms) + ' s' } else { '' }
	} else if route.target == host.gateway_welcome_target {
		ui_text('默认欢迎页（Welcome）')
	} else {
		'Forward → ' + route.target
	}
	return route.domain + route.path + (if route.exact { ' (exact)' } else { '' }) + '   ' + target + (if route.http_only { ' (HTTP only)' } else { '' })
}

fn (app &Workshop) gateway_diff() []string {
	mut lines := []string{}
	if app.gateway_editor.migrate {
		lines << ui_text('迁移旧网关路由到 gateway.routes.toml')
	}
	for route in app.gateway_editor.routes {
		if route !in app.component_gateway.routes { lines << '−  ' + gateway_route_label(route) }
	}
	for route in app.component_gateway.routes {
		if route !in app.gateway_editor.routes { lines << '+  ' + gateway_route_label(route) }
	}
	return lines
}
