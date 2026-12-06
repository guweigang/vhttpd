module main

import net.openssl
import runtime_plan
import server_lifecycle

$if use_openssl && vhttpd_openssl_context ? {
	#include <openssl/ssl.h>
	#insert "@VMODROOT/src/tls_sni_context.h"
}

fn C.vhttpd_sni_add(voidptr, &char, &char, &char) int
fn C.vhttpd_tls_load_files(voidptr, &char, &char) int
fn C.vhttpd_tls_load_pem(voidptr, &char, u32, &char, u32) int
fn C.vhttpd_sni_validate_pem(&char, &char, u32, &char, u32) int
fn C.vhttpd_sni_add_pem(voidptr, &char, &char, u32, &char, u32) int
fn C.vhttpd_sni_enable(voidptr, int)

fn tls_listener_config(cfg server_lifecycle.ServerRuntimeConfig) !openssl.SSLConnectConfig {
	base := openssl.SSLConnectConfig{
		cert:     cfg.ssl_cert
		cert_key: cfg.ssl_cert_key
	}
	listener := cfg.plan.listeners[cfg.plan_listener_id] or { return base }
	certificates := listener.tls.certificates
	if certificates.len == 0 { return base }
	$if use_openssl && vhttpd_openssl_context ? {
		return openssl.SSLConnectConfig{
			...base
			server_context_setup: fn [base, certificates] (context voidptr) ! {
				if C.vhttpd_tls_load_files(context, base.cert.str, base.cert_key.str) != 1 {
					return error('could not load the default TLS certificate and key')
				}
				load_tls_sni_context(context, certificates)!
			}
		}
	} $else {
		return error('SNI certificates require an OpenSSL build with server context support')
	}
}

fn load_tls_sni_context(context voidptr, certificates []runtime_plan.TlsCertificatePlan) ! {
	$if use_openssl && vhttpd_openssl_context ? {
		for certificate in certificates {
			for host in certificate.hosts {
				if C.vhttpd_sni_add(context, host.str, certificate.cert.str,
					certificate.cert_key.str) != 1 {
					return error('could not load SNI certificate and key for ${host}')
				}
			}
		}
		C.vhttpd_sni_enable(context, 0)
	} $else {
		return error('SNI certificates require an OpenSSL build with server context support')
	}
}

struct ManagedTlsCredentials {
	cert string
	key  string
}

fn managed_tls_credentials(host string, cert string, key string) !ManagedTlsCredentials {
	$if use_openssl && vhttpd_openssl_context ? {
		if C.vhttpd_sni_validate_pem(host.str, cert.str, u32(cert.len), key.str, u32(key.len)) == 1 {
			return ManagedTlsCredentials{ cert: cert, key: key }
		}
	}
	return error('invalid TLS certificate or private key for ${host}')
}

fn managed_sni_listener_config(mut target ManagedTlsListener) !openssl.SSLConnectConfig {
	$if use_openssl && vhttpd_openssl_context ? {
		return openssl.SSLConnectConfig{
			cert:                 target.config.ssl_cert
			cert_key:             target.config.ssl_cert_key
			server_context_setup: fn [mut target] (context voidptr) ! {
				target.mu.@lock()
				credentials := target.published.clone()
				target.mu.unlock()
				load_managed_sni_context(context, credentials)!
			}
		}
	} $else {
		return error('SNI certificates require an OpenSSL build with server context support')
	}
}

fn load_managed_sni_context(context voidptr, credentials map[string]ManagedTlsCredentials) ! {
	$if use_openssl && vhttpd_openssl_context ? {
		mut names := credentials.keys()
		if names.len == 0 { return error('no managed TLS certificates are ready') }
		names.sort()
		first := credentials[names[0]]
		if C.vhttpd_tls_load_pem(context, first.cert.str, u32(first.cert.len), first.key.str, u32(first.key.len)) != 1 {
			return error('could not load the default managed TLS certificate')
		}
		for name in names {
			pair := credentials[name]
			if C.vhttpd_sni_add_pem(context, name.str, pair.cert.str, u32(pair.cert.len), pair.key.str, u32(pair.key.len)) != 1 {
				return error('could not load managed TLS credentials for ${name}')
			}
		}
		C.vhttpd_sni_enable(context, 1)
	} $else {
		return error('SNI certificates require an OpenSSL build with server context support')
	}
}
