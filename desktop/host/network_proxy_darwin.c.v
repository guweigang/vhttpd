module host

#flag darwin -framework CFNetwork
#flag darwin -framework CoreFoundation
#include "@VMODROOT/desktop/host/network_proxy_macos.h"

fn C.vhttpd_macos_http_proxy(&char, &char, int) int

fn macos_http_proxy(url string) !string {
	mut result := [1024]char{}
	match C.vhttpd_macos_http_proxy(&char(url.str), &result[0], result.len) {
		0 { return '' }
		1 { return unsafe { cstring_to_vstring(&result[0]).clone() } }
		else { return error('系统代理需要自动配置或使用了不受支持的协议，请设置 HTTP 代理地址。') }
	}
}
