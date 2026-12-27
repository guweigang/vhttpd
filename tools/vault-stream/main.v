// Offline archive encryption. A distinct, externally held key is required.
// The format is a libsodium secretstream header followed by fixed-size records.
// Only a verified final record permits publishing the output.
module main

import encoding.hex
import os

#flag darwin -I/opt/homebrew/opt/libsodium/include
#flag darwin -L/opt/homebrew/opt/libsodium/lib
#flag -lsodium
#include <sodium.h>

fn C.sodium_init() int
fn C.crypto_secretstream_xchacha20poly1305_statebytes() u64
fn C.crypto_secretstream_xchacha20poly1305_init_push(voidptr, &u8, &u8) int
fn C.crypto_secretstream_xchacha20poly1305_init_pull(voidptr, &u8, &u8) int
fn C.crypto_secretstream_xchacha20poly1305_push(voidptr, &u8, &u64, &u8, u64, voidptr, u64, u8) int
fn C.crypto_secretstream_xchacha20poly1305_pull(voidptr, &u8, &u64, &u8, &u8, u64, voidptr, u64) int

const block = 1024 * 1024
const overhead = 17
const final_tag = u8(3)

fn transform(seal bool, key_path string, path string, dest string) ! {
	if os.exists(dest) || os.is_link(dest) || os.is_link(key_path) || (os.stat(key_path)!.mode & 0o077) != 0 {
		return error('unsafe file permissions or output exists')
	}
	key := hex.decode(os.read_file(key_path)!.trim_space())!
	if key.len != 32 || C.sodium_init() < 0 { return error('invalid archive key') }
	mut state := []u8{len: int(C.crypto_secretstream_xchacha20poly1305_statebytes())}
	mut src := os.open(path)!
	defer { src.close() }
	size := os.file_size(path)
	mut out := os.create(dest)!
	mut complete := false
	defer {
		out.close()
		if !complete { os.rm(dest) or {} }
	}
	os.chmod(dest, 0o600)!
	mut pos := u64(0)
	mut header := []u8{len: 24}
	if seal {
		if C.crypto_secretstream_xchacha20poly1305_init_push(state.data, header.data, key.data) != 0 {
			return error('initialization failed')
		}
		if out.write(header)! != header.len { return error('short write') }
	} else {
		pos = 24
		if src.read_bytes_into(0, mut header)! != 24 || C.crypto_secretstream_xchacha20poly1305_init_pull(state.data, header.data, key.data) != 0 {
			return error('invalid header')
		}
	}
	width := if seal { block } else { block + overhead }
	mut input := []u8{len: width}
	mut output := []u8{len: block + overhead}
	for pos < size {
		wanted := if size - pos > u64(width) { width } else { int(size - pos) }
		n := src.read_bytes_into(pos, mut input)!
		if n != wanted || (!seal && n <= overhead) { return error('invalid record') }
		pos += u64(n)
		expected := if pos == size { final_tag } else { u8(0) }
		mut written := u64(0)
		if seal {
			if C.crypto_secretstream_xchacha20poly1305_push(state.data, output.data, &written, input.data, n, unsafe { nil }, 0, expected) != 0 {
				return error('seal failed')
			}
		} else {
			mut tag := u8(0)
			if C.crypto_secretstream_xchacha20poly1305_pull(state.data, output.data, &written, &tag, input.data, n, unsafe { nil }, 0) != 0 || tag != expected {
				return error('archive authentication failed')
			}
		}
		if out.write(output[..int(written)])! != int(written) { return error('short write') }
		if expected == final_tag { complete = true }
	}
	if !complete { return error('missing final record') }
}

fn main() {
	if os.args.len != 5 || os.args[1] !in ['seal', 'open'] {
		eprintln('usage: vault-stream seal|open KEY INPUT NEW_OUTPUT')
		exit(2)
	}
	transform(os.args[1] == 'seal', os.args[2], os.args[3], os.args[4]) or {
		eprintln(err.msg())
		exit(1)
	}
}
