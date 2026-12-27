module app_variables

import app_meta
import os
import rand

fn test_blobs_are_immutable_local_and_installation_scoped() ! {
	root := os.join_path(os.real_path(os.temp_dir()), rand.uuid_v4())
	defer { os.rmdir_all(root) or {} }
	store := Store{ root: os.join_path(root, 'private', 'state'), key: 'first', declarations: {
		'mail_attachments': app_meta.Variable{}
	} }
	other := Store{ ...store, key: 'second' }
	data := [u8(0), 1, 255, 13, 10]
	id := store.put_blob(data)!
	assert store.put_blob(data)! == id
	assert store.get_blob(id, data.len)! == data
	if _ := store.get_blob('../other', 100) {
		assert false
	}
	if _ := store.get_blob(id, 2) {
		assert false
	}
	if _ := other.get_blob(id, 100) {
		assert false
	}
	dir := store.blob_dir()!
	assert os.ls(dir)!.len == 1
	os.write_file(os.join_path(dir, id), 'test')!
	if _ := store.get_blob(id, 100) {
		assert false
	}
}
