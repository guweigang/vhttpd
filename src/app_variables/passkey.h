#pragma once
#include <fido.h>
#include <fido/es256.h>
#include <string.h>

// WebAuthn "none" attestation. The caller checks clientData, RP hash and flags.
static int vh_passkey_extract(const unsigned char *data, size_t len,
 const unsigned char *id, size_t idlen, unsigned char *pub) {
 fido_init(0);
 fido_cred_t *c = fido_cred_new();
 if (!c) return 0;
 int ok = fido_cred_set_type(c, COSE_ES256) == FIDO_OK &&
  fido_cred_set_authdata_raw(c,data,len)==FIDO_OK &&
  fido_cred_id_len(c)==idlen && !memcmp(fido_cred_id_ptr(c),id,idlen) &&
  fido_cred_pubkey_len(c)==64;
 if(ok) memcpy(pub,fido_cred_pubkey_ptr(c),64);
 fido_cred_free(&c);
 return ok;
}

static int vh_passkey_verify(const unsigned char *data, size_t len,
 const unsigned char *client, size_t size, const unsigned char *sig, size_t n,
 const unsigned char *pub, const unsigned char *rp) {
 fido_init(0);
 fido_assert_t *a=fido_assert_new();
 es256_pk_t *pk=es256_pk_new();
 int ok = a && pk && es256_pk_from_ptr(pk,pub,64)==FIDO_OK &&
  fido_assert_set_count(a,1)==FIDO_OK &&
  fido_assert_set_clientdata(a,client,size)==FIDO_OK &&
  fido_assert_set_rp(a,(const char *)rp)==FIDO_OK &&
  fido_assert_set_up(a,FIDO_OPT_TRUE)==FIDO_OK &&
  fido_assert_set_uv(a,FIDO_OPT_TRUE)==FIDO_OK &&
  fido_assert_set_authdata_raw(a,0,data,len)==FIDO_OK &&
  fido_assert_set_sig(a,0,sig,n)==FIDO_OK &&
  fido_assert_verify(a,0,COSE_ES256,pk)==FIDO_OK;
 if(pk) es256_pk_free(&pk);
 if(a) fido_assert_free(&a);
 return ok;
}
