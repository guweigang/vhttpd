// Each default SSL_CTX owns a complete SNI table through OpenSSL ex_data.
// Creating a replacement context constructs a fresh table before publication.
struct vhttpd_sni_certificate {
	char *host;
	SSL_CTX *credentials;
	struct vhttpd_sni_certificate *next;
};

static CRYPTO_ONCE vhttpd_sni_once = CRYPTO_ONCE_STATIC_INIT;
static int vhttpd_sni_index = -1;

static void vhttpd_sni_free(void *parent, void *data, CRYPTO_EX_DATA *owner,
		int index, long arg, void *argp) {
	struct vhttpd_sni_certificate *entry = data;
	while (entry != NULL) {
		struct vhttpd_sni_certificate *next = entry->next;
		OPENSSL_free(entry->host);
		SSL_CTX_free(entry->credentials);
		OPENSSL_free(entry);
		entry = next;
	}
}

static void vhttpd_sni_init_index(void) {
	vhttpd_sni_index = SSL_CTX_get_ex_new_index(0, NULL, NULL, NULL, vhttpd_sni_free);
}

static int vhttpd_sni_select(SSL *ssl, int *alert, void *owner) {
	SSL_CTX *ctx = owner;
	const char *host = SSL_get_servername(ssl, TLSEXT_NAMETYPE_host_name);
	struct vhttpd_sni_certificate *entry = SSL_CTX_get_ex_data(ctx, vhttpd_sni_index);
	if (host == NULL) return SSL_TLSEXT_ERR_NOACK;
	const char *dot = strchr(host, '.');
	struct vhttpd_sni_certificate *wildcard = NULL;
	for (; entry != NULL; entry = entry->next) {
		if (entry->host[0] != '*') {
			if (OPENSSL_strcasecmp(host, entry->host) == 0) break;
		} else if (dot != NULL && dot != host && dot - host <= 63 &&
				host[0] != '-' && dot[-1] != '-' &&
				strspn(host, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-") == (size_t)(dot - host) &&
				OPENSSL_strcasecmp(dot, entry->host + 1) == 0) {
			wildcard = entry;
		}
	}
	if (entry == NULL) entry = wildcard;
	if (entry != NULL) {
		STACK_OF(X509) *chain = NULL;
		SSL_CTX_get0_chain_certs(entry->credentials, &chain);
		if (SSL_use_cert_and_key(ssl, SSL_CTX_get0_certificate(entry->credentials),
				SSL_CTX_get0_privatekey(entry->credentials), chain, 1) == 1) {
			return SSL_TLSEXT_ERR_OK;
		}
		*alert = SSL_AD_INTERNAL_ERROR;
		return SSL_TLSEXT_ERR_ALERT_FATAL;
	}
	return SSL_TLSEXT_ERR_NOACK;
}

static int vhttpd_sni_store(SSL_CTX *ctx, const char *host, SSL_CTX *credentials) {
	if (!CRYPTO_THREAD_run_once(&vhttpd_sni_once, vhttpd_sni_init_index) ||
			vhttpd_sni_index < 0) {
		SSL_CTX_free(credentials);
		return 0;
	}
	struct vhttpd_sni_certificate *entry = OPENSSL_zalloc(sizeof(*entry));
	if (entry == NULL) {
		SSL_CTX_free(credentials);
		return 0;
	}
	entry->credentials = credentials;
	entry->host = OPENSSL_strdup(host);
	entry->next = SSL_CTX_get_ex_data(ctx, vhttpd_sni_index);
	if (entry->host == NULL || !SSL_CTX_set_ex_data(ctx, vhttpd_sni_index, entry)) {
		OPENSSL_free(entry->host);
		SSL_CTX_free(credentials);
		OPENSSL_free(entry);
		return 0;
	}
	return 1;
}

static int vhttpd_tls_load_files(SSL_CTX *ctx, const char *cert, const char *key) {
	return SSL_CTX_use_certificate_chain_file(ctx, cert) == 1 &&
		SSL_CTX_use_PrivateKey_file(ctx, key, SSL_FILETYPE_PEM) == 1 &&
		SSL_CTX_check_private_key(ctx) == 1;
}

static int vhttpd_sni_add(SSL_CTX *ctx, const char *host, const char *cert, const char *key) {
	SSL_CTX *credentials = SSL_CTX_new(TLS_server_method());
	if (credentials == NULL) return 0;
	if (!vhttpd_tls_load_files(credentials, cert, key)) {
		SSL_CTX_free(credentials);
		return 0;
	}
	return vhttpd_sni_store(ctx, host, credentials);
}

static int vhttpd_tls_load_pem(SSL_CTX *ctx, const char *cert, unsigned cert_len,
		const char *key, unsigned key_len) {
	return v_net_openssl_SSL_CTX_use_certificate_chain_memory(ctx, cert, cert_len) == 1 &&
		v_net_openssl_SSL_CTX_use_PrivateKey_memory(ctx, key, key_len) == 1 &&
		SSL_CTX_check_private_key(ctx) == 1;
}

static int vhttpd_sni_validate_pem(const char *host, const char *cert, unsigned cert_len,
		const char *key, unsigned key_len) {
	SSL_CTX *credentials = SSL_CTX_new(TLS_server_method());
	if (credentials == NULL) return 0;
	int valid = 0;
	if (vhttpd_tls_load_pem(credentials, cert, cert_len, key, key_len)) {
		X509 *leaf = SSL_CTX_get0_certificate(credentials);
		valid = X509_check_host(leaf, host, 0, 0, NULL) == 1 &&
			X509_cmp_current_time(X509_get0_notBefore(leaf)) == -1 &&
			X509_cmp_current_time(X509_get0_notAfter(leaf)) == 1;
	}
	SSL_CTX_free(credentials);
	return valid;
}

static int vhttpd_sni_add_pem(SSL_CTX *ctx, const char *host, const char *cert, unsigned cert_len,
		const char *key, unsigned key_len) {
	SSL_CTX *credentials = SSL_CTX_new(TLS_server_method());
	if (credentials == NULL) return 0;
	if (!vhttpd_tls_load_pem(credentials, cert, cert_len, key, key_len)) {
		SSL_CTX_free(credentials);
		return 0;
	}
	return vhttpd_sni_store(ctx, host, credentials);
}

static int vhttpd_sni_select_managed(SSL *ssl, int *alert, void *owner) {
	int selected = vhttpd_sni_select(ssl, alert, owner);
	if (selected == SSL_TLSEXT_ERR_NOACK && SSL_get_servername(ssl, TLSEXT_NAMETYPE_host_name) != NULL) {
		*alert = SSL_AD_UNRECOGNIZED_NAME;
		return SSL_TLSEXT_ERR_ALERT_FATAL;
	}
	return selected;
}

static void vhttpd_sni_enable(SSL_CTX *ctx, int managed) {
	SSL_CTX_set_tlsext_servername_callback(ctx,
		managed ? vhttpd_sni_select_managed : vhttpd_sni_select);
	SSL_CTX_set_tlsext_servername_arg(ctx, ctx);
	// OpenSSL selects SNI after session lookup. Avoid resuming a session
	// established under another name on this shared context.
	SSL_CTX_set_session_cache_mode(ctx, SSL_SESS_CACHE_OFF);
	SSL_CTX_set_options(ctx, SSL_OP_NO_TICKET);
	SSL_CTX_set_num_tickets(ctx, 0);
}
