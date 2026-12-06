module main

$if use_openssl ? {
	#include <openssl/pem.h>
	#include <openssl/x509.h>
}

fn C.BIO_new_file(&char, &char) voidptr
fn C.BIO_free(voidptr) int
fn C.PEM_read_bio_X509(voidptr, voidptr, voidptr, voidptr) voidptr
fn C.X509_free(voidptr)
fn C.X509_get0_notBefore(voidptr) voidptr
fn C.X509_get0_notAfter(voidptr) voidptr
fn C.X509_cmp_current_time(voidptr) int

fn validate_tls_certificate_time(path string) ! {
	$if use_openssl ? {
		source := C.BIO_new_file(path.str, c'r')
		if source == unsafe { nil } { return error('TLS certificate file unavailable') }
		defer { C.BIO_free(source) }
		certificate := C.PEM_read_bio_X509(source, unsafe { nil }, unsafe { nil }, unsafe { nil })
		if certificate == unsafe { nil } { return error('invalid TLS certificate PEM') }
		defer { C.X509_free(certificate) }
		if C.X509_cmp_current_time(C.X509_get0_notBefore(certificate)) != -1
			|| C.X509_cmp_current_time(C.X509_get0_notAfter(certificate)) != 1 {
			return error('TLS certificate is outside its validity period')
		}
	} $else {
		return error('managed TLS requires OpenSSL listener reload support')
	}
}
