module executor

import vjsx
import os
import hy2

fn fetch_transport() !vjsx.FetchGlobalsConfig {
	$if vhttpd_hy2 ? {
		server := os.getenv('VHTTPD_HY2_SERVER')
		if server != '' {
			path := os.getenv('VHTTPD_HY2_PASSWORD_FILE')
			st := os.lstat(path)!
			if st.get_filetype() != .regular || st.mode & 0o077 != 0 {
				return error('hy2: expected private password file')
			}
			cfg := hy2.Router{
				config: hy2.Config{
					server:      server
					server_name: os.getenv('VHTTPD_HY2_SNI')
					password:    os.read_file(path)!.trim_right('\r\n')
					ca_pem:      os.read_file(os.getenv_opt('VHTTPD_HY2_CA_FILE') or { '/etc/ssl/certs/ca-certificates.crt' })!
				}
			}
			hosts := os.getenv('VHTTPD_HY2_HOSTS').to_lower().split(',').map(it.trim_space())
			if '' in hosts || cfg.config.password == '' || cfg.config.server_name == '' {
				return error('hy2: incomplete configuration')
			}
			return vjsx.FetchGlobalsConfig{
				proxy_selector: fn [cfg, hosts] (url string) !string {
					return cfg.proxy_for(url, hosts)
				}
			}
		}
	}
	return vjsx.FetchGlobalsConfig{}
}
