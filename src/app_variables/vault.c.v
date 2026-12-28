module app_variables

import crypto.rand
import encoding.hex

$if managed_vault ? {
	#flag darwin -I/opt/homebrew/opt/libsodium/include
	#flag darwin -L/opt/homebrew/opt/libsodium/lib
	#flag -lsodium
	#include <sodium.h>
}

fn C.sodium_init() int
fn C.crypto_aead_xchacha20poly1305_ietf_encrypt(&u8, &u64, &u8, u64, &u8, u64, voidptr, &u8, &u8) int
fn C.crypto_aead_xchacha20poly1305_ietf_decrypt(&u8, &u64, voidptr, &u8, u64, &u8, u64, &u8, &u8) int

fn vault_seal(raw string, scope string) !string {
	$if managed_vault ? {
		return vault_seal_key(raw, scope, master_key()!)
	}
	return error('vault_disabled')
}

fn vault_seal_key(raw string, scope string, key []u8) !string {
	if key.len != 32 { return error('vault_unavailable') }
	$if managed_vault ? {
		if C.sodium_init() < 0 { return error('vault_unavailable') }
		mut buf := rand.bytes(24)!
		buf << []u8{len: raw.len + 16}
		mut n := u64(0)
		if C.crypto_aead_xchacha20poly1305_ietf_encrypt(unsafe { &buf[24] }, &n, raw.str, raw.len, scope.str, scope.len, unsafe { nil }, buf.data, key.data) != 0 {
			return error('vault_unavailable')
		}
		return 'v1.' + buf.hex()
	}
	return error('vault_disabled')
}

fn vault_open(raw string, scope string) !string {
	$if managed_vault ? {
		return vault_open_key(raw, scope, master_key()!)
	}
	return error('vault_disabled')
}

fn vault_open_key(raw string, scope string, key []u8) !string {
	if key.len != 32 { return error('vault_unavailable') }
	$if managed_vault ? {
		if !raw.starts_with('v1.') || raw.len < 85 || C.sodium_init() < 0 {
			return error('vault_unavailable')
		}
		buf := hex.decode(raw[3..])!
		mut plain := []u8{len: buf.len - 40}
		mut n := u64(0)
		if C.crypto_aead_xchacha20poly1305_ietf_decrypt(plain.data, &n, unsafe { nil }, unsafe { &buf[24] }, buf.len - 24, scope.str, scope.len, buf.data, key.data) != 0 {
			return error('vault_unavailable')
		}
		return plain.bytestr()
	}
	return error('vault_disabled')
}
