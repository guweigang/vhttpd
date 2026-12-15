module config

import net.http

// Restrict the target to an origin so both transports use the same request URI.
pub fn validate_proxy_target(origin string, protocols []string) ! {
	rp := http.new_single_host_reverse_proxy(origin)!
	target := rp.config.target
	if target.hostname() == '' || target.path !in ['', '/'] || origin.contains_any('@?# \r\n\t') || (target.port() != '' && target.port().int() !in 1 .. 65536) {
		return error('proxy upstream must be an HTTP(S) origin')
	}
	if protocols.len > 0 && target.scheme != 'http' {
		return error('Upgrade requires a plain HTTP upstream')
	}
	for protocol in protocols {
		if protocol == '' || protocol.bytes().any(!it.is_alnum() && it !in [`-`, `.`, `_`]) {
			return error('invalid proxy upgrade protocol')
		}
	}
}
