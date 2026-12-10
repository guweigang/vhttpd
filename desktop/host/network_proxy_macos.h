#include <CFNetwork/CFNetwork.h>
#include <stdio.h>
#include <string.h>

// Return 1 for a manual HTTP proxy, 0 for direct, and -1 for an unsupported route.
static int vhttpd_macos_http_proxy(const char *target, char *out, int capacity) {
    CFDictionaryRef settings = CFNetworkCopySystemProxySettings();
    if (!settings) {
        return 0;
    }
    CFURLRef url = CFURLCreateWithBytes(NULL, (const UInt8 *)target, strlen(target),
                                       kCFStringEncodingUTF8, NULL);
    if (!url) {
        CFRelease(settings);
        return 0;
    }
    CFArrayRef routes = CFNetworkCopyProxiesForURL(url, settings);
    CFRelease(url);
    CFRelease(settings);
    if (!routes) {
        return 0;
    }
    int result = 0;
    if (CFArrayGetCount(routes) > 0) {
        CFDictionaryRef route = CFArrayGetValueAtIndex(routes, 0);
        CFStringRef type = CFDictionaryGetValue(route, kCFProxyTypeKey);
        if (type && !CFEqual(type, kCFProxyTypeNone)) {
            result = -1;
            if (CFEqual(type, kCFProxyTypeHTTP) || CFEqual(type, kCFProxyTypeHTTPS)) {
                CFStringRef name = CFDictionaryGetValue(route, kCFProxyHostNameKey);
                CFNumberRef number = CFDictionaryGetValue(route, kCFProxyPortNumberKey);
                char host[512];
                int port = 0;
                if (name && number && CFStringGetCString(name, host, sizeof(host), kCFStringEncodingUTF8)
                    && CFNumberGetValue(number, kCFNumberIntType, &port) && port > 0 && port <= 65535) {
                    const char *format = strchr(host, ':') && host[0] != '['
                        ? "http://[%s]:%d" : "http://%s:%d";
                    int size = snprintf(out, capacity, format, host, port);
                    if (size > 0 && size < capacity) {
                        result = 1;
                    }
                }
            }
        }
    }
    CFRelease(routes);
    return result;
}
