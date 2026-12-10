module host

import net
import net.urllib
import os

fn proxy_env(environment map[string]string, name string) string {
	value := environment[name].trim_space()
	return if value != '' { value } else { environment[name.to_upper()].trim_space() }
}

fn proxy_bypassed(hostname string, port int, exceptions string) bool {
	target_host := hostname.trim_right('.').to_lower()
	if target_host == 'localhost' || target_host.ends_with('.localhost') || target_host == '::1' { return true }
	loopback := net.parse_cidr('127.0.0.0/8') or { return false }
	if loopback.contains(target_host) { return true }
	for entry in exceptions.split_any(',;') {
		rule := entry.trim_space().to_lower()
		if rule == '*' || (rule == '<local>' && !target_host.contains('.') && !target_host.contains(':')) { return true }
		if rule.contains('/') {
			subnet := net.parse_cidr(rule) or { continue }
			if subnet.contains(target_host) { return true }
			continue
		}
		name, rule_port := if rule.count(':') > 1 && !rule.starts_with('[') {
			rule, ''
		} else {
			urllib.split_host_port(rule)
		}
		if rule_port != '' && rule_port != port.str() { continue }
		domain := name.trim('[]').trim_left('*.').trim_right('.')
		if domain != '' && (target_host == domain || target_host.ends_with('.' + domain)) { return true }
	}
	return false
}

fn system_http_proxy(url string) !string {
	$if macos { return macos_http_proxy(url) }
	return ''
}

fn http_connect_proxy(raw string) !urllib.URL {
	endpoint := urllib.parse(raw) or { return error('HTTP 代理地址无效，请使用 http://主机:端口。') }
	port := endpoint.port()
	if endpoint.scheme != 'http' || endpoint.hostname() == '' || endpoint.host.ends_with(':')
		|| endpoint.path !in ['', '/'] || endpoint.raw_query != '' || endpoint.fragment != ''
		|| (port != '' && (port.int() < 1 || port.int() > 65535 || !port.bytes().all(it.is_digit()))) {
		return error('HTTP 代理地址无效，请使用 http://主机:端口。')
	}
	return endpoint
}

fn ssh_proxy_setting(target_host string, port int, environment map[string]string) !string {
	if proxy_bypassed(target_host, port, proxy_env(environment, 'no_proxy')) { return '' }
	for key in ['https_proxy', 'http_proxy', 'all_proxy'] {
		value := proxy_env(environment, key)
		if value != '' { return value }
	}
	return system_http_proxy('https://' + proxy_authority(target_host, port))
}

fn proxy_authority(target_host string, port int) string {
	return if target_host.contains(':') { '[${target_host}]:${port}' } else { '${target_host}:${port}' }
}

struct SshProxyRoute {
	options []string
	url string
}

fn (route SshProxyRoute) environment(base map[string]string) map[string]string {
	mut environment := base.clone()
	if route.url != '' { environment['VHTTPD_SSH_CONNECT_PROXY'] = route.url }
	return environment
}

fn ssh_proxy_route(executable string, destination []string, target_host string, port int) !SshProxyRoute {
	$if !windows {
		environment := os.environ()
		initial_port := if port > 0 { port } else { 22 }
		if proxy_bypassed(target_host, initial_port, '') { return SshProxyRoute{} }
		has_environment_proxy := ['https_proxy', 'http_proxy', 'all_proxy'].any(proxy_env(environment, it) != '')
		if !has_environment_proxy {
			// A configured SSH jump can still be used with a desktop PAC route.
			if candidate := system_http_proxy('https://' + proxy_authority(target_host, initial_port)) {
				if candidate == '' { return SshProxyRoute{} }
			}
		}
		mut args := ['-G']
		args << destination
		output := RuntimeJob{}.command(executable, args, 3000) or {
			return error('无法读取 OpenSSH 的目标连接配置。')
		}
		return ssh_proxy_route_from_config(output, target_host, environment, os.executable())!
	}
	return SshProxyRoute{}
}

fn ssh_proxy_route_from_config(output string, alias string, environment map[string]string, executable string) !SshProxyRoute {
	mut target_host := ''
	mut port := 0
	for line in output.split_into_lines() {
		key, value := line.split_once(' ') or { continue }
		match key {
			'hostname' { target_host = value.trim_space() }
			'port' { port = value.trim_space().int() }
			'proxycommand', 'proxyjump' {
				if value.trim_space() != 'none' { return SshProxyRoute{} }
			}
			else {}
		}
	}
	if !valid_proxy_ssh_target(target_host, port) { return error('OpenSSH 返回的代理目标无效。') }
	if proxy_bypassed(alias, port, proxy_env(environment, 'no_proxy')) { return SshProxyRoute{} }
	url := ssh_proxy_setting(target_host, port, environment)!
	if url == '' { return SshProxyRoute{} }
	http_connect_proxy(url)!
	// OpenSSH also expands percent tokens in ProxyCommand. Only the helper
	// path is arbitrary. The resolved destination was checked above.
	command := shell_quote(executable.replace('%', '%%')) + ' --ssh-http-connect ' + shell_quote(target_host) + ' ' + port.str()
	return SshProxyRoute{
		options: ['-o', 'ProxyCommand=' + command, '-o', 'ProxyUseFdpass=no',
			'-o', 'NoHostAuthenticationForProxyCommand=no']
		url: url
	}
}

fn valid_proxy_ssh_target(target_host string, port int) bool {
	return target_host.len > 0 && port > 0 && port <= 65535 && !target_host.starts_with('-')
		&& target_host.bytes().all(it.is_alnum() || it in [u8(`.`), `-`, `_`, `:`])
}
