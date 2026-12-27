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
