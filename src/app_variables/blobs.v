module app_variables

import crypto.sha256
import os
import rand

// Immutable, installation-scoped content. Callers supply no filesystem paths.
pub fn (s Store) blob_dir() !string {
	if !s.declares('mail_attachments') || s.root == '' || s.key == '' || s.key.bytes().any(!it.is_alnum() && it != 45 && it != 95) {
		return error('attachments_disabled')
	}
	s.open()!
	base := os.join_path(s.root, 'blobs')
	dir := os.join_path(base, s.key)
	for path in [base, dir] {
		if os.is_link(path) { return error('unsafe_blob_store') }
		os.mkdir_all(path, mode: 0o700)!
	}
	return dir
}

pub fn (s Store) put_blob(data []u8) !string {
	dir := s.blob_dir()!
	digest := sha256.sum(data).hex()
	target := os.join_path(dir, digest)
	if os.is_link(target) { return error('unsafe_blob_store') }
	if os.exists(target) {
		s.get_blob(digest, data.len)!
		return digest
	}
	if s.hosted() && s.declares('managed_blob_bytes') {
		limit := s.policy('managed_blob_bytes').i64()
		mut db := s.open()!
		// Serialize check + rename, including asynchronous IMAP imports.
		db.update('blob_usage', s.key, fn [dir, target, data, limit] (raw string) !string {
			if os.exists(target) { return raw }
			next := blob_usage(dir)! + data.len
			if next > limit { return error('storage_limit') }
			write_blob(dir, target, data)!
			return next.str()
		})!
	} else {
		write_blob(dir, target, data)!
	}
	return digest
}

fn write_blob(dir string, target string, data []u8) ! {
	tmp := os.join_path(dir, '.' + rand.uuid_v4())
	defer { os.rm(tmp) or {} }
	os.write_file_array(tmp, data)!
	os.chmod(tmp, 0o600)!
	os.rename(tmp, target)!
}

pub fn (s Store) get_blob(digest string, max_size int) ![]u8 {
	if digest.len != 64 || !digest.bytes().all(it.is_hex_digit()) {
		return error('invalid_blob_id')
	}
	path := os.join_path(s.blob_dir()!, digest)
	if os.is_link(path) || !os.is_file(path) || os.file_size(path) > u64(max_size) {
		return error('blob_unavailable')
	}
	bytes := os.read_bytes(path)!
	if sha256.sum(bytes).hex() != digest { return error('blob_unavailable') }
	return bytes
}
