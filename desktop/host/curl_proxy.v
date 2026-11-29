module host

import net.urllib
import os

struct CurlProxySettings {
	server string
	bypass string
}

fn curl_proxy_options(url string, environment map[string]string, settings CurlProxySettings) []string {
	// curl already handles these variables, including NO_PROXY. Explicit user
	// configuration takes precedence over the Windows desktop proxy setting.
	keys := environment.keys().map(it.to_lower())
	if ['https_proxy', 'all_proxy'].any(it in keys) {
		return []string{}
	}
	mut server := ''
	mut socks := ''
	for item in settings.server.split_any('; \t\r\n').filter(it != '') {
		if !item.contains('=') {
			server = item
			break
		}
		protocol, address := item.split_once('=') or { continue }
		if protocol.to_lower() == 'https' { server = address }
		if protocol.to_lower() == 'socks' { socks = 'socks5h://' + address }
	}
	if server == '' { server = socks }
	if server == '' { return []string{} }
	if 'no_proxy' !in keys {
		hostname := (urllib.parse(url) or { return []string{} }).hostname().to_lower()
		for item in settings.bypass.split_any('; \t\r\n').filter(it != '') {
			pattern := item.to_lower()
			if (pattern == '<local>' && !hostname.contains('.')) || hostname.match_glob(pattern) {
				return ['--proxy', '']
			}
		}
	}
	return ['--proxy', server]
}

fn runtime_curl_options(url string) []string {
	$if windows {
		return curl_proxy_options(url, os.environ(), windows_user_proxy())
	}
	return []string{}
}

fn (job RuntimeJob) curl(url string, args []string, limit_ms i64) !string {
	mut command := ['--disable']
	command << runtime_curl_options(url)
	command << args
	command << url
	return job.command(runtime_curl(), command, limit_ms)
}
