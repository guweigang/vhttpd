// Explicit, live test only. No OAuth credentials or real authorization codes.
module main

import hy2
import net.http
import os

fn main() {
	probe() or {
		eprintln(err.msg())
		exit(1)
	}
}

fn probe() ! {
	path := os.getenv('VHTTPD_HY2_PASSWORD_FILE')
	st := os.lstat(path)!
	if st.get_filetype() != .regular || st.mode & 0o077 != 0 {
		return error('private password file required')
	}
	router := hy2.Router{
		config: hy2.Config{
			server:      os.getenv('VHTTPD_HY2_SERVER')
			server_name: os.getenv('VHTTPD_HY2_SNI')
			password:    os.read_file(path)!.trim_right('\r\n')
			ca_pem:      os.read_file(os.getenv_opt('VHTTPD_HY2_CA_FILE') or { '/etc/ssl/certs/ca-certificates.crt' })!
		}
	}
	hosts := ['oauth2.googleapis.com', 'openidconnect.googleapis.com']
	for i, url in ['https://oauth2.googleapis.com/token',
		'https://openidconnect.googleapis.com/v1/userinfo'] {
		selected := router.proxy_for(url, hosts)!
		if selected == '' { return error('missing HY2 route') }
		response := http.fetch(
			url:            url
			proxy:          http.new_http_proxy(selected)!
			validate:       true
			method:         if i == 0 { http.Method.post } else { http.Method.get }
			max_retries:    1
			allow_redirect: false
		)!
		println('${hosts[i]} HTTP ${response.status_code}')
		if response.status_code != [400, 401][i] { return error('unexpected HTTP status') }
	}
}
