module host

import app_bundle
import os

const gateway_marker = app_bundle.gateway_marker
pub const gateway_welcome_target = app_bundle.gateway_welcome_target

fn gateway_rules(name string, zone string, port int, redirect int, input []app_bundle.GatewayRoute) !string {
	return app_bundle.render_gateway_rules(name, zone, port, redirect, input, false)
}

fn render_gateway_rules(name string, zone string, port int, redirect int, input []app_bundle.GatewayRoute, legacy bool) !string {
	return app_bundle.render_gateway_rules(name, zone, port, redirect, input, legacy)
}

pub struct GatewayEditor {
pub:
	source   string
	name     string
	zone     string
	port     int
	redirect int
	original string
	routes   []app_bundle.GatewayRoute
}

// Only replace the generated section. Reject hand-edited rules instead of
// losing custom policies, adapters or concurrent source edits.
pub fn read_gateway(source string, name string) !GatewayEditor {
	text := os.read_file(source)!
	if !text.contains(gateway_marker) { return error('未找到网关路由配置。') }
	view := app_bundle.parse_gateway(text, name)!
	if view.read_only { return error('路由已手动修改，请直接编辑组件源码。') }
	return GatewayEditor{ source: source, name: name, zone: view.zone, port: view.port, redirect: view.redirect, original: text, routes: view.routes }
}

pub fn (editor GatewayEditor) save(routes []app_bundle.GatewayRoute) ! {
	next := editor.original.all_before(gateway_marker) + gateway_rules(editor.name, editor.zone, editor.port, editor.redirect, routes)!
	if os.is_link(editor.source) || os.read_file(editor.source)! != editor.original {
		return error('网关源码已变更，请重新打开。')
	}
	if next != editor.original { component_write(editor.source, next.bytes(), 0o600)! }
}
