module host

#flag windows -lwinhttp
#include "@VMODROOT/desktop/host/curl_proxy_windows.h"

@[typedef]
struct C.VhttpdUserProxy {
	server &u16
	bypass &u16
}

fn C.vhttpd_user_proxy() C.VhttpdUserProxy
fn C.vhttpd_free_user_proxy(C.VhttpdUserProxy)

fn windows_user_proxy() CurlProxySettings {
	settings := C.vhttpd_user_proxy()
	defer { C.vhttpd_free_user_proxy(settings) }
	return CurlProxySettings{
		server: if isnil(settings.server) { '' } else { unsafe { string_from_wide(settings.server) } }
		bypass: if isnil(settings.bypass) { '' } else { unsafe { string_from_wide(settings.bypass) } }
	}
}
