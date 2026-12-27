module hy2

import net.http
import net

fn test_tcp_frame() ! {
	assert request_frame('x:443')! == [u8(0x44), 1, 5, 120, 58, 52, 52, 51, 0]
	for value in ['', 'a'.repeat(2049), 'a\r\nb', 'a\x00'] {
		if _ := request_frame(value) {
			assert false
		}
	}
}

fn test_relay_destination_and_capability() ! {
	cfg := Router{}
	hosts := ['example.org']
	assert cfg.proxy_for('https://example.org.evil/', hosts)! == ''
	for invalid in ['http://example.org/', 'https://example.org:80/', 'https://guest@example.org/'] {
		if _ := cfg.proxy_for(invalid, hosts) {
			assert false
		}
	}
	url := cfg.proxy_for('https://example.org/test?email=a@b', hosts)!
	assert url.starts_with('http://v:')
	mut tcp := net.dial_tcp(url.all_after('@'))!
	defer { tcp.close() or {} }
	tcp.write_string('CONNECT example.org:443 HTTP/1.1\r\n\r\n')!
	mut buf := []u8{len: 128}
	n := tcp.read(mut buf) or { 0 }
	assert n == 0
	proxy := http.new_http_proxy(cfg.proxy_for('https://example.org/', hosts)!)!
	proxy.dial('example.org:443') or {
		assert err.msg().contains('502')
		return
	}
	assert false
}
