module main

import hy2
import egress
import os

fn main() {
	cfg := hy2.Config{
		server:      os.getenv('BENCH_SERVER')
		server_name: os.getenv('BENCH_SNI')
		password:    os.read_file(os.getenv('BENCH_PASSWORD_FILE'))!.trim_space()
		ca_pem:      os.read_file('/etc/ssl/certs/ca-certificates.crt')!
	}
	router := hy2.Router{ config: cfg }
	mut matcher := egress.new_matcher(egress.compile('IP-CIDR,127.0.0.1/32,jp\nMATCH,REJECT')!)
	url := 'https://127.0.0.1/favicon.ico'
	for {
		if os.get_line() != 'next' { break }
		d := matcher.resolve(url)!
		if d.outbound != 'jp' { exit(1) }
		println(router.proxy_for(url, [d.host])!)
		flush_stdout()
	}
}
