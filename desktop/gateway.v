module main

import app_meta
import host
import ui

const dns_resolver_auto_label = '自动（按服务商推荐）'
const dns_resolver_alidns_url = 'https://dns.alidns.com/resolve'
const dns_resolver_dnspod_url = 'https://doh.pub/dns-query'
const dns_resolver_cloudflare_url = 'https://cloudflare-dns.com/dns-query'

fn dns_resolver_choices() map[string]string {
	return {
		ui_text(dns_resolver_auto_label):        ''
		'阿里 DNS DoH (dns.alidns.com)':         dns_resolver_alidns_url
		'DNSPod DoH (doh.pub)':                  dns_resolver_dnspod_url
		'Cloudflare DoH (cloudflare-dns.com)':   dns_resolver_cloudflare_url
	}
}

fn dns_resolver_label(url string) string {
	for label, value in dns_resolver_choices() {
		if value == url {
			return label
		}
	}
	return ui_text(dns_resolver_auto_label)
}

fn acme_instance_fields(a host.Gateway, width f64, top f64, ready bool, mut rows []ui.Element) f64 {
	providers := app_meta.dns_providers() or { return top }
	mut names := providers.keys()
	names.sort()
	rows << ui.label('component_dns_help', ui_text('DNS-01 · 根域名和泛域名合并签发。默认使用测试 CA 和本机 HTTPS 监听，预览时绑定目标环境的凭据。'), ui.rect(0, top, width, 52), ui.TextStyle{ size: 13, color: workbench_colors.muted, lines: 2 })
	mut y := top + 58
	rows << label('component_dns_zone_label', '根域名', 0, y, width, 13, workbench_colors.ink)
	rows << input('component_dns_zone', a.zone, 'example.com', 0, y + 25, width, ready)
	y += 74
	rows << label('component_dns_provider_label', 'DNS 服务商', 0, y, width, 13, workbench_colors.ink)
	rows << form_select('component_dns_provider', a.provider, names, ui.rect(0, y + 25, width, 36), ready)
	y += 74
	resolver_options := [
		ui_text(dns_resolver_auto_label),
		'阿里 DNS DoH (dns.alidns.com)',
		'DNSPod DoH (doh.pub)',
		'Cloudflare DoH (cloudflare-dns.com)',
	]
	rows << label('component_dns_resolver_label', 'DNS 验证解析器（DoH）', 0, y, width - 162, 13, workbench_colors.ink)
	rows << label('component_dns_propagation_label', '传播超时（秒）', width - 152, y, 152, 13, workbench_colors.ink)
	rows << form_select('component_dns_resolver', dns_resolver_label(a.resolver_url), resolver_options, ui.rect(0, y + 25, width - 162, 36), ready)
	_, default_timeout := host.recommended_dns_resolver_and_timeout(a.provider)
	rows << input('component_dns_propagation', a.propagation_timeout_seconds, if default_timeout != '' { default_timeout } else { '120' }, width - 152, y + 25, 152, ready)
	y += 74
	for field in providers[a.provider].resources {
		key := app_meta.dns_option(field)
		caption := if key == 'dns_exclusive_zone' {
			ui_text('Namecheap 会替换整个区域。确认独占写入后输入 true')
		} else {
			field.trim_right('?') + if field.ends_with('?') {
				' · ' + ui_text('可选')
			} else {
				' *'
			}
		}
		rows << label('component_resource_label_' + key, caption, 0, y, width, 13, workbench_colors.ink)
		rows << input('component_resource_' + key, a.resources[key], '', 0, y + 25, width, ready)
		y += 74
	}
	return y
}

fn gateway_options(app &Workshop, width f64, top f64, ready bool, mut rows []ui.Element) f64 {
	rows << label('component_gateway_redirect_label', 'HTTP 跳转端口（0 关闭，通常为 80）', 0, top + 7, width - 110, 13, workbench_colors.ink)
	rows << input('component_gateway_redirect', app.gateway_redirect, '0', width - 100, top, 100, ready)
	for i, key in ['public', 'production'] {
		title := if i == 0 {
			'监听所有 IPv4 地址（默认仅本机）'
		} else {
			'使用 Let’s Encrypt 正式证书（默认测试证书）'
		}
		value := if i == 0 {
			app.component_gateway.public_access
		} else {
			app.component_gateway.production
		}
		rows << ui.Element{ ...ui.checkbox('component_gateway_' + key, ui_text(title), value, ui.rect(0, top + 46 + i * 34, width, 28), ui.TextStyle{ size: 13, color: workbench_colors.ink }), enabled: ready }
	}
	return top + 122
}

fn (app &Workshop) gateway_choices() map[string]string {
	mut choices := map[string]string{}
	for a in app.workspace_data().applications {
		if a.builtin_entry != '' { continue }
		for l in a.listeners {
			if l.control || l.tls || l.protocol != 'http' || !a.pipelines.any(it.ingress == 'listener:' + l.id) {
				continue
			}
			title := if a.label != '' { a.label } else { a.id }
			endpoint := if l.transport == 'internal' { ' · internal' } else { ' :' + l.port.str() }
			choices[title + ' · ' + l.id + endpoint] = l.id
		}
	}
	return choices
}

fn (mut app Workshop) gateway_event(event string) {
	action := event.all_after('component_gateway_')
	mut g := &app.component_gateway
	match action {
		'public' { g.public_access = !g.public_access }
		'production' { g.production = !g.production }
		'redirect' { app.gateway_redirect = ui.text(event) }
		'add' { g.routes << host.GatewayRoute{ path: '/', target: host.gateway_welcome_target } }
		else {
			index := action.all_after_last('_').int()
			if index < 0 || index >= g.routes.len { return }
			match action.all_before('_') {
				'remove' {
					if g.routes.len > 1 { g.routes.delete(index) }
				}
				'domain' { g.routes[index].domain = ui.text(event) }
				'path' { g.routes[index].path = ui.text(event) }
				'target' {
					selected := ui.text(event)
					if selected == ui_text('默认欢迎页（Welcome）') {
						g.routes[index].external = false
						g.routes[index].target = host.gateway_welcome_target
					} else if selected == ui_text('外部地址（Proxy）') {
						if !g.routes[index].external { g.routes[index].target = '' }
						g.routes[index].external = true
					} else {
						g.routes[index].target = app.gateway_choices()[selected] or { return }
						g.routes[index].external = false
					}
				}
				'upstream' {
					if g.routes[index].external { g.routes[index].target = ui.text(event) }
				}
				else { return }
			}
		}
	}
	app.reset_component_preview()
}

fn gateway_routes_view(app &Workshop, width f64, top f64, ready bool, mut rows []ui.Element) f64 {
	choices := app.gateway_choices()
	welcome_label := ui_text('默认欢迎页（Welcome）')
	mut titles := [welcome_label]
	mut app_titles := choices.keys()
	app_titles.sort()
	titles << app_titles
	titles << ui_text('外部地址（Proxy）')
	rows << label('component_gateway_title', '域名路由', 0, top + 6, width - 135, 16, workbench_colors.ink)
	rows << button('component_gateway_add', '+ 添加路由', width - 124, top, 124, false, ready)
	hint := if choices.len == 0 {
		'当前没有本地应用，可直接转发到“默认欢迎页（Welcome）”或外部地址。'
	} else if app.gateway_editor.source != '' {
		'保存会写入关联的本地源码，确认更新后才在目标环境生效。'
	} else {
		'本地应用走进程内 Forward，外部地址走 Proxy；也可指向内置默认欢迎页。'
	}
	rows << ui.label('component_gateway_help', ui_text(hint), ui.rect(0, top + 40, width, 44), ui.TextStyle{ size: 13, color: workbench_colors.muted, lines: 2 })
	mut y := top + 90
	for i, route in app.component_gateway.routes {
		mut selected := if route.target == host.gateway_welcome_target {
			welcome_label
		} else if route.target == '' {
			ui_text('选择目标应用')
		} else {
			ui_text('目标不可用') + ' · ' + route.target
		}
		for title, id in choices { if route.target == id { selected = title } }
		if route.external { selected = ui_text('外部地址（Proxy）') }
		rows << label('component_gateway_domain_label_${i}', '域名', 0, y, width - 172, 12, workbench_colors.muted)
		rows << label('component_gateway_path_label_${i}', '路径前缀', width - 162, y, 162, 12, workbench_colors.muted)
		rows << input('component_gateway_domain_${i}', route.domain, 'www.example.com', 0, y + 24, width - 172, ready)
		rows << input('component_gateway_path_${i}', route.path, '/', width - 162, y + 24, 162, ready)
		rows << label('component_gateway_target_label_${i}', '目标应用', 0, y + 76, 76, 12, workbench_colors.muted)
		rows << form_select('component_gateway_target_${i}', selected, titles, ui.rect(78, y + 68, width - 166, 36), ready && titles.len > 0)
		rows << button('component_gateway_remove_${i}', '移除', width - 78, y + 69, 78, false, ready && app.component_gateway.routes.len > 1)
		if route.external {
			rows << input('component_gateway_upstream_' + i.str(), route.target, 'https://api.example.com', 0, y + 114, width, ready)
			y += 46
		}
		y += 128
	}
	return y
}
