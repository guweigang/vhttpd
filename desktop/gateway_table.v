module main

import app_bundle
import host
import ui

const gateway_modal_id = 'gateway_route_modal'

struct GatewayDraft {
mut:
	open    bool
	index   int = -1
	route   app_bundle.GatewayRoute
	message string
	timeout string
}

// Preserve millisecond precision without rounding through floating point.
fn timeout_seconds(ms int) string {
	if ms == 0 { return '' }
	whole := (ms / 1000).str()
	if ms % 1000 == 0 { return whole }
	return whole + '.' + (1000 + ms % 1000).str()[1..].trim_right('0')
}

fn parse_timeout_seconds(raw string) !int {
	value := raw.trim_space()
	if value == '' { return 0 }
	parts := value.split('.')
	whole := parts[0]
	fraction := if parts.len == 2 { parts[1] } else { '' }
	if parts.len > 2 || whole.len !in 1 .. 5 || !whole.bytes().all(it.is_digit())
		|| (parts.len == 2 && (fraction.len !in 1 .. 4 || !fraction.bytes().all(it.is_digit()))) {
		return error('请输入 0 至 3600 秒，最多保留三位小数。')
	}
	ms := whole.int() * 1000 + (fraction + '000')[..3].int()
	if ms > 3600000 { return error('请输入 0 至 3600 秒，最多保留三位小数。') }
	return ms
}

fn (mut app Workshop) gateway_event(event string) {
	if app.gateway_editor.read_only { return }
	action := event.all_after('component_gateway_')
	mut g := &app.component_gateway
	match action {
		'public' { g.public_access = !g.public_access }
		'production' { g.production = !g.production }
		'redirect' { app.gateway_redirect = ui.text(event) }
		'add' {
			app.gateway_draft = GatewayDraft{ open: true, route: app_bundle.GatewayRoute{ target: host.gateway_welcome_target } }
			return
		}
		else {
			i := action.all_after_last('_').int()
			if i < 0 || i >= g.routes.len { return }
			route := g.routes[i]
			if action.starts_with('edit_') {
				app.gateway_draft = GatewayDraft{ open: true, index: i, route: route, timeout: timeout_seconds(route.read_timeout_ms) }
			} else if action.starts_with('append_') {
				app.gateway_draft = GatewayDraft{ open: true, route: app_bundle.GatewayRoute{ ...route, path: '', read_timeout_ms: 0 } }
			}
			return
		}
	}
	app.reset_component_preview()
}

fn (mut app Workshop) apply_route() ! {
	draft := app.gateway_draft
	mut route := draft.route
	route.domain = route.domain.trim_space().to_lower()
	route.path = route.path.trim_space()
	route.target = route.target.trim_space()
	if !route.exact && route.path.starts_with('/') && !route.path.contains('//') && route.path.len > 1 {
		route.path = route.path.trim_right('/')
	}
	if !route.external || route.target.starts_with('https://') { route.http_only = false }
	route.read_timeout_ms = if route.external { parse_timeout_seconds(draft.timeout)! } else { 0 }
	zone := app.component_gateway.zone.trim_space().to_lower()
	if zone == '' { return error('请先填写根域名。') }
	if route.domain == '' { return error('请填写域名。') }
	if !route.external && route.target != host.gateway_welcome_target && route.target !in app.gateway_choices().values() {
		return error('请选择目标应用的 HTTP 监听器。')
	}
	mut next := app.component_gateway.routes.clone()
	if draft.index == -1 {
		next << route
	} else {
		if draft.index >= next.len { return error('目标不可用') }
		next[draft.index] = route
	}
	name := if app.component_name == '' { 'gateway' } else { app.component_name }
	app_bundle.render_gateway_rules(name, zone, 443, 0, next, false)!
	if next != app.component_gateway.routes {
		app.component_gateway.routes = next
		app.reset_component_preview()
	}
}

fn (mut app Workshop) route_event(event string) {
	if !app.gateway_draft.open { return }
	mut d := &app.gateway_draft
	d.message = ''
	match event {
		'route_cancel' { app.gateway_draft = GatewayDraft{} }
		'route_domain' { d.route.domain = ui.text(event) }
		'route_path' { d.route.path = ui.text(event) }
		'route_exact' { d.route.exact = !d.route.exact }
		'route_ws' { d.route.http_only = !d.route.http_only }
		'route_target' {
			selected := ui.text(event)
			if selected == ui_text('外部地址（Proxy）') {
				if !d.route.external { d.route.target = '' }
				d.route.external = true
			} else {
				d.route.target = if selected == ui_text('默认欢迎页（Welcome）') {
					host.gateway_welcome_target
				} else {
					app.gateway_choices()[selected] or { return }
				}
				d.route.external = false
				d.route.http_only = false
			}
		}
		'route_timeout' { d.timeout = ui.text(event) }
		'route_upstream' {
			if d.route.external { d.route.target = ui.text(event) }
		}
		'route_remove' {
			if d.index < 0 || d.index >= app.component_gateway.routes.len || app.component_gateway.routes.len <= 1 {
				return
			}
			app.component_gateway.routes.delete(d.index)
			app.reset_component_preview()
			app.gateway_draft = GatewayDraft{}
		}
		'route_save' {
			app.apply_route() or {
				d.message = err.msg()
				return
			}
			app.gateway_draft = GatewayDraft{}
		}
		else {}
	}
}

// Keep indices into the original draft. Visual grouping must not change dispatch order.
fn gateway_groups(routes []app_bundle.GatewayRoute) map[string][]int {
	mut groups := map[string][]int{}
	for i, route in routes { groups[route.domain.trim_space().to_lower()] << i }
	return groups
}

fn gateway_routes_view(app &Workshop, width f64, top f64, ready bool, mut rows []ui.Element) f64 {
	routes := app.component_gateway.routes
	groups := gateway_groups(routes)
	mut domains := groups.keys()
	domains.sort()
	zone := app.component_gateway.zone.trim_space().to_lower()
	if zone in domains {
		domains.delete(domains.index(zone))
		domains.prepend(zone)
	}
	choices := app.gateway_choices()
	rows << label('component_gateway_title', ui_text('域名路由') + '  ·  ' + domains.len.str() + ' ' + ui_text('个域名') + ' · ' + routes.len.str() + ' ' + ui_text('条路由'), 0, top + 5, width - 145, 16, workbench_colors.ink)
	rows << button('component_gateway_add', '+ 添加路由', width - 132, top, 132, false, ready && zone != '')
	hint := if app.gateway_editor.read_only {
		'只读 · 当前版本无法保留全部配置，仅显示已识别的路由。'
	} else if app.gateway_editor.migrate {
		'旧版网关将在确认发布时迁移，保留当前监听、证书和凭据。'
	} else if zone == '' {
		'请先填写根域名。'
	} else {
		'添加或编辑后，预览并确认发布才会生效。'
	}
	rows << label('component_gateway_help', hint, 0, top + 38, width, 13, workbench_colors.muted)
	mut y := top + 72
	path_w := (width - 144) * 0.45
	target_x := path_w + 84
	for domain in domains {
		indices := groups[domain]
		first := indices[0]
		key := 'gateway_group_${first}'
		rows << ui.view(key, ui.rect(0, y, width, 36), ui.BoxStyle{ bg: workbench_colors.sidebar, radius: 6 }, [
			label(key + '_name', if domain == '' { ui_text('根域名') } else { domain }, 12, 5, width - 150, 15, workbench_colors.ink),
			painted_button('component_gateway_append_${first}', ui_text('+ 添加路径'), ui.rect(width - 122, 2, 118, 32), ui.BoxStyle{ bg: workbench_colors.sidebar, radius: 5 }, if ready && domain != '' {
				workbench_colors.accent
			} else {
				workbench_colors.muted
			}, ready && domain != '', .center, 4),
		])
		y += 39
		for j, title in ['路径', '匹配', '目标应用 / 上游'] {
			x := [12.0, path_w + 18, target_x][j]
			rows << label(key + '_col_${j}', title, x, y, [path_w, 62.0, width - target_x - 64][j], 12, workbench_colors.muted)
		}
		y += 26
		for i in indices {
			route := routes[i]
			mut target := if route.external {
				route.target
			} else if route.target == host.gateway_welcome_target {
				ui_text('默认欢迎页（Welcome）')
			} else {
				route.target
			}
			if !route.external {
				for title, id in choices { if id == route.target { target = title } }
			} else if route.site != '' && width >= 610 {
				target = route.site + ' · ' + route.target
			}
			row := 'gateway_row_${i}'
			rows << ui.view(row, ui.rect(0, y, width, 36), ui.BoxStyle{ bg: workbench_colors.paper, border_bottom: 1, border_color: workbench_colors.line }, [
				label(row + '_path', route.path, 12, 5, path_w, 13, workbench_colors.ink),
				label(row + '_match', if route.exact { '精确' } else { '前缀' }, path_w + 18, 5, 62, 12, workbench_colors.muted),
				label(row + '_target', target, target_x, 5, width - target_x - 64, 13, workbench_colors.ink),
				painted_button('component_gateway_edit_${i}', ui_text('编辑'), ui.rect(width - 60, 2, 56, 32), ui.BoxStyle{ bg: workbench_colors.paper, radius: 5 }, workbench_colors.accent, ready, .center, 3),
			])
			y += 36
		}
		y += 14
	}
	return y
}

fn gateway_dialog(app &Workshop, bounds ui.Rect) !ui.Element {
	d := app.gateway_draft
	route := d.route
	width := connection_dialog_width(bounds) - 48
	choices := app.gateway_choices()
	welcome := ui_text('默认欢迎页（Welcome）')
	proxy := ui_text('外部地址（Proxy）')
	mut titles := choices.keys()
	titles.sort()
	titles.prepend(welcome)
	titles << proxy
	mut selected := if route.external {
		proxy
	} else if route.target == host.gateway_welcome_target {
		welcome
	} else {
		ui_text('目标不可用') + ' · ' + route.target
	}
	for title, id in choices { if id == route.target { selected = title } }
	mut form := [
		label('route_domain_caption', '域名', 0, 0, width, 13, workbench_colors.muted),
		input('route_domain', route.domain, app.component_gateway.zone, 0, 26, width, true),
		label('route_path_caption', '路径', 0, 72, width, 13, workbench_colors.muted),
		input('route_path', route.path, '/', 0, 98, width, true),
		ui.checkbox('route_exact', ui_text('仅匹配此路径，不含子路径'), route.exact, ui.rect(0, 140, width, 28), ui.TextStyle{ size: 13, color: workbench_colors.ink }),
		label('route_target_caption', '目标应用', 0, 178, width, 13, workbench_colors.muted),
		form_select('route_target', selected, titles, ui.rect(0, 204, width, 36), true),
	]
	mut y := 252.0
	if route.external {
		form << label('route_upstream_caption', '上游地址', 0, y, width, 13, workbench_colors.muted)
		form << input('route_upstream', route.target, 'http://127.0.0.1:8080', 0, y + 26, width, true)
		y += 70
		form << label('route_timeout_caption', '读取超时（秒）', 0, y, width, 13, workbench_colors.muted)
		form << input('route_timeout', d.timeout, '默认', 0, y + 26, 128, true)
		form << label('route_timeout_help', '留空或填 0 使用默认值，最长 3600 秒。', 142, y + 31, width - 142, 12, workbench_colors.muted)
		y += 70
		if !route.target.trim_space().starts_with('https://') {
			form << ui.checkbox('route_ws', ui_text('允许 WebSocket 升级'), !route.http_only, ui.rect(0, y, width, 28), ui.TextStyle{ size: 13, color: workbench_colors.ink })
			y += 36
		}
	}
	if d.message != '' {
		form << ui.label('route_feedback', ui_text(d.message), ui.rect(0, y, width, 44), ui.TextStyle{ size: 13, color: workbench_colors.ink, lines: 2 })
		y += 48
	}
	if d.index >= 0 && app.component_gateway.routes.len > 1 {
		form << button('route_remove', '移除路由', 0, y + 6, 128, false, true)
	}
	form << button('route_save', if d.index < 0 { '添加路由' } else { '保存修改' }, width - 142, y + 6, 142, true, true)
	return connection_dialog(gateway_modal_id, 'route_cancel', if d.index < 0 {
		'添加路由'
	} else {
		'编辑路由'
	}, bounds, form)
}
