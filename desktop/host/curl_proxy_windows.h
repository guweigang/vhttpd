#ifndef VHTTPD_DESKTOP_CURL_PROXY_WINDOWS_H
#define VHTTPD_DESKTOP_CURL_PROXY_WINDOWS_H

#include <windows.h>
#include <winhttp.h>

typedef struct {
    WCHAR *server;
    WCHAR *bypass;
} VhttpdUserProxy;

static VhttpdUserProxy vhttpd_user_proxy(void) {
    WINHTTP_CURRENT_USER_IE_PROXY_CONFIG config = {0};
    VhttpdUserProxy result = {0};
    if (WinHttpGetIEProxyConfigForCurrentUser(&config)) {
        result.server = config.lpszProxy;
        result.bypass = config.lpszProxyBypass;
    } else {
        if (config.lpszProxy) GlobalFree(config.lpszProxy);
        if (config.lpszProxyBypass) GlobalFree(config.lpszProxyBypass);
    }
    if (config.lpszAutoConfigUrl) GlobalFree(config.lpszAutoConfigUrl);
    return result;
}

static void vhttpd_free_user_proxy(VhttpdUserProxy proxy) {
    if (proxy.server) GlobalFree(proxy.server);
    if (proxy.bypass) GlobalFree(proxy.bypass);
}

#endif
