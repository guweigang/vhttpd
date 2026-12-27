module host

import app_bundle
import app_meta
import json2 as json

// Source configuration is portable. The destination supplies the dns binding.
pub struct Gateway {
pub mut:
	zone                        string
	provider                    string = 'aliyun'
	resolver_url                string
	propagation_timeout_seconds string
	resources                   map[string]string
	routes                      []app_bundle.GatewayRoute
	public_access               bool
	production                  bool
	redirect_port               int
}

const domestic_dns_providers = ['aliyun', 'aliesa', 'tencentcloud', 'huaweicloud', 'volcengine',
	'baiducloud', 'rainyun', 'westcn']

pub fn recommended_dns_resolver_and_timeout(provider string) (string, string) {
	if provider in domestic_dns_providers {
		return 'https://dns.alidns.com/resolve', '660'
	}
	return '', ''
}

pub fn (a Gateway) component(name string, port int) !(string, app_meta.CredentialRequirement) {
	zone := a.zone.trim_space().to_lower()
	if zone.len > 251 || !zone.contains('.') || zone.split('.').any(it == '' || it.len > 63 || it.starts_with('-') || it.ends_with('-')) || !zone.bytes().all(it.is_alnum() || it in [
		`-`,
		`.`,
	]) {
		return error('请输入有效的 DNS 根域名，例如 example.com。')
	}
	providers := app_meta.dns_providers()!
	spec := providers[a.provider] or { return error('请选择 DNS 服务商。') }
	mut options := []string{}
	for field in spec.resources {
		key := app_meta.dns_option(field)
		value := a.resources[key].trim_space()
		if value == '' && field.ends_with('?') { continue }
		if value == '' || value.contains('$') || value.bytes().any(it < 32) {
			return error('请填写 DNS 服务商的必填参数。')
		}
		if key == 'dns_exclusive_zone' && value != 'true' {
			return error('请先确认此区域仅由当前实例写入。')
		}
		options << key + ' = ' + json.encode(value)
	}
	resolver_url := a.resolver_url.trim_space()
	if resolver_url != '' {
		if !resolver_url.starts_with('https://') || resolver_url.contains('$')
			|| resolver_url.contains('?') || resolver_url.contains('#')
			|| resolver_url.bytes().any(it <= 32) {
			return error('请输入有效的 HTTPS DoH 解析器地址。')
		}
		options << 'dns_resolver_url = ' + json.encode(resolver_url)
	}
	propagation_timeout := a.propagation_timeout_seconds.trim_space()
	if propagation_timeout != '' {
		secs := propagation_timeout.int()
		if !propagation_timeout.bytes().all(it.is_digit()) || secs < 1 || secs > 900 {
			return error('DNS 传播超时应为 1–900 秒。')
		}
		options << 'dns_propagation_timeout_seconds = ' + json.encode(propagation_timeout)
	}
	address := if a.public_access { '0.0.0.0' } else { '127.0.0.1' }
	ca := if a.production { 'acme-v02' } else { 'acme-staging-v02' }
	text := 'version = 2

[listeners.${name}]
protocol = "http"
transport = "tcp"
host = "${address}"
port = ${port}

[listeners.${name}.tls]
activation = "when_certificate_ready"
managed_by = "${name}"

[[listeners.${name}.tls.certificates]]
hosts = ["${zone}", "*.${zone}"]
cert = ".runtime/tls.pem"
cert_key = ".runtime/tls.pem"

[engines.${name}]
kind = "vjsx"
entry = "builtin:acme"
module_root = "."

[engines.${name}.options]
directory = "https://${ca}.api.letsencrypt.org/directory"
listener = "${name}"
state_dir = ".runtime"
challenge = "dns-01"
dns_provider = "${a.provider}"
dns_zone = "${zone}"
${options.join('\n')}
'
	mut header := text
	if a.redirect_port != 0 {
		if a.redirect_port !in 1 .. 65536 || a.redirect_port == port {
			return error('HTTP 跳转端口无效或与 HTTPS 端口重复。')
		}
		header += '[listeners.${name}_http]
protocol = "http"
transport = "tcp"
host = "${address}"
port = ${a.redirect_port}
'
	}
	return header + gateway_rules(name, zone, port, a.redirect_port, a.routes)!, app_meta.CredentialRequirement{ kind: spec.kind, required: true, description: 'DNS-01 · ' + zone }
}
