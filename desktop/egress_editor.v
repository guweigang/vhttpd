module main

import egress
import ui

struct RouteDraft {
mut:
	kind     string = 'DOMAIN'
	value    string
	outbound string = 'DIRECT'
}

struct RouteEditor {
mut:
	items   []RouteDraft
	target  string
	result  string
	invalid bool
}

fn route_editor(raw string) RouteEditor {
	rules := egress.compile(raw) or { return RouteEditor{ invalid: true } }
	mut editor := RouteEditor{}
	for r in rules {
		editor.items << RouteDraft{ kind: r.kind, value: r.value, outbound: r.outbound }
	}
	return editor
}

fn (e RouteEditor) encode() string {
	mut lines := []string{}
	for r in e.items {
		lines << egress.Rule{ kind: r.kind, value: r.value.trim_space(), outbound: r.outbound }.line()
	}
	return lines.join('\n')
}

fn (e RouteEditor) validate() ![]egress.Rule {
	for item in e.items {
		if item.value.contains_any(',\r\n') { return error('每行只能填写一个匹配值。') }
	}
	return egress.compile(e.encode()) or { return error('检查匹配值、重复条件和规则顺序。MATCH 必须在最后。') }
}

fn (mut e RouteEditor) event(id string) {
	e.result = ''
	if id == 'profile_route_add' {
		mut pos := e.items.len
		if pos > 0 && e.items.last().kind == 'MATCH' { pos-- }
		e.items.insert(pos, RouteDraft{})
		return
	}
	if id == 'profile_route_target' {
		e.target = ui.text(id)
		return
	}
	if id == 'profile_route_preview' {
		rules := e.validate() or {
			e.result = err.msg()
			return
		}
		if rules.len == 0 {
			e.result = '无应用策略，使用默认网络。'
			return
		}
		d := egress.route(rules, e.target.trim_space()) or {
			e.result = '请输入完整的 HTTP 或 HTTPS 地址。'
			return
		}
		e.result = if d.number == 0 {
			'未命中 · DIRECT'
		} else {
			'第 ' + d.number.str() + ' 条 · ' + rules[d.number - 1].kind + ' → ' + d.outbound
		}
		return
	}
	i := id.all_after_last('_').int()
	if i < 0 || i >= e.items.len { return }
	match id.all_before_last('_') {
		'profile_route_kind' {
			e.items[i].kind = ui.text(id)
			if e.items[i].kind == 'MATCH' { e.items[i].value = '' }
		}
		'profile_route_value' { e.items[i].value = ui.text(id) }
		'profile_route_exit' { e.items[i].outbound = ui.text(id) }
		'profile_route_remove' { e.items.delete(i) }
		'profile_route_up', 'profile_route_down' {
			j := if id.starts_with('profile_route_up_') { i - 1 } else { i + 1 }
			if j >= 0 && j < e.items.len {
				e.items[i], e.items[j] = e.items[j], e.items[i]
			}
		}
		else {}
	}
}

fn (p ProfileEditor) route_view(mut rows []ui.Element, width f64, top f64, ready bool) f64 {
	e := p.routes
	mut y := top
	rows << label('network_title', '当前应用 · 出口规则', 0, y, width, 16, workbench_colors.ink)
	y += 30
	if e.invalid {
		rows << label('network_error', '配置格式无效，请先重新配置有序规则。', 0, y, width, 14, workbench_colors.muted)
		return y + 48
	}
	rows << label('network_help', '从上到下首次命中生效。未命中直连，MATCH 放在最后。', 0, y, width, 13, workbench_colors.muted)
	y += 32
	kinds := ['DOMAIN', 'DOMAIN-SUFFIX', 'IP-CIDR', 'DST-PORT', 'MATCH']
	mut exits := ['DIRECT', 'REJECT']
	for info in p.catalog.profiles { exits << info.id }
	for i, item in e.items {
		key := 'profile_route_'
		idx := '_' + i.str()
		rows << label('route_number' + idx, (i + 1).str(), 0, y + 8, 26, 13, workbench_colors.muted)
		rows << form_select(key + 'kind' + idx, item.kind, kinds, ui.rect(28, y, 155, 36), ready)
		placeholder := match item.kind {
			'IP-CIDR' { '10.0.0.0/8' }
			'DST-PORT' { '443' }
			'MATCH' { '所有目标' }
			'DOMAIN-SUFFIX' { 'example.org（含子域）' }
			else { 'api.example.org' }
		}
		rows << input(key + 'value' + idx, item.value, placeholder, 191, y, width - 191, ready && item.kind != 'MATCH')
		y += 44
		rows << form_select(key + 'exit' + idx, item.outbound, exits, ui.rect(28, y, width - 234, 36), ready)
		rows << button(key + 'up' + idx, '上移', width - 198, y, 60, false, ready && i > 0)
		rows << button(key + 'down' + idx, '下移', width - 130, y, 60, false, ready && i + 1 < e.items.len)
		rows << button(key + 'remove' + idx, '删除', width - 62, y, 62, false, ready)
		y += 56
	}
	y = p.health_view(mut rows, width, y, ready)
	rows << button('profile_route_add', '添加规则', 0, y, 100, false, ready)
	rows << button('profile_apply_routes', '保存策略', 110, y, 100, true, ready && (e.encode() != p.catalog.network_rules || p.health != p.catalog.health))
	y += 46
	rows << label('network_restart', '保存后自动更新。预览使用当前草稿，不发起连接。', 0, y, width, 13, workbench_colors.muted)
	y += 30
	rows << input('profile_route_target', e.target, 'https://oauth2.googleapis.com/token', 0, y, width - 112, ready)
	rows << button('profile_route_preview', '预览路由', width - 102, y, 102, false, ready && e.target != '')
	y += 44
	if e.result != '' {
		rows << label('route_result', e.result, 0, y, width, 14, workbench_colors.ink)
		y += 30
	}
	y += 14
	rows << label('network_profiles', '环境共享出口 · 密码加密保存', 0, y, width, 16, workbench_colors.ink)
	return y + 36
}
