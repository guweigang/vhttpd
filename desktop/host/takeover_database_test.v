module host

import config
import os
import time

fn test_takeover_database_scopes_export_and_restores_local_direct_binding() ! {
	root := os.join_path(os.real_path(os.temp_dir()), 'vhttpd-managed-db-${time.ticks()}')
	os.mkdir_all(root)!
	defer { os.rmdir_all(root) or {} }
	path := os.join_path(root, 'vhttpd.toml')
	db_path := os.join_path(root, 'database.toml')
	initial := 'version=2\ninclude=["database.toml"]\n[engines.app]\nkind="vjsx"\nentry="app.mts"\nresources=["resource:db/wechat"]\n'
	databases := '[resources.db.wechat]\nkind="mysql"\noptions.host="127.0.0.1"\nport=13387\n\n[resources.db.other]\nkind="mysql"\noptions.host="localhost"\n'
	os.write_file(path, initial)!
	os.write_file(db_path, databases)!
	resources := takeover_database_resources(path, 'app')!
	assert resources == ['db/wechat']

	remote := '/remote/vhttpd.toml'
	workspace := SharedConfigWorkspace{
		config_path: remote
		files:       [SharedConfigSource{
			source: SharedConfigSourcePath{ path: remote }
			value:  'version=2\n' + databases
		}]
	}
	app := RuntimeApplication{ resources: [ApplicationItem{ id: 'db/wechat', kind: 'mysql' }] }
	export := takeover_database_export(workspace, app, resources, 'desktop_db_test', 24562, 'ab'.repeat(32))!
	assert export.changes.len == 1
	assert export.changes[0].value.contains('options.resource="db/wechat"')
	assert !export.changes[0].value.contains('options.resource="db/other"')
	assert export.changes[0].value.contains('host="127.0.0.1"')
	if _ := takeover_database_export(workspace, app, ['db/other'], 'desktop_db_test', 24562, 'ab'.repeat(32)) {
		assert false
	}
	relay := SharedRelay{ id: 'ab'.repeat(12), name: 'Temporary', relay_id: 'desktop_db_test', url: 'ws://127.0.0.1:24563/desktop-database', token: export.token }
	bundle := takeover_database_client(path, relay, resources)!
	assert bundle.files.len == 2
	for file in bundle.files { os.write_file(file.path, file.value)! }
	plan := config.load_runtime_plan_file(path)!
	assert plan.resources['db/wechat'].options.strings['relay'] == 'relay:desktop_db_test'
	assert plan.resources['db/wechat'].options.strings['host'] == ''
	assert plan.resources['db/wechat'].options.ints['port'] == 0
	assert plan.resources['db/other'].options.strings['host'] == 'localhost'
	restored := restore_takeover_database(bundle)!
	assert restored
	already_restored := restore_takeover_database(bundle)!
	assert !already_restored
	assert os.read_file(path)! == initial
	assert os.read_file(db_path)! == databases
}

fn test_database_relay_never_changes_a_mysql_binding_shared_by_local_engines() ! {
	root := os.join_path(os.real_path(os.temp_dir()), 'vhttpd-managed-db-shared-${time.ticks()}')
	os.mkdir_all(root)!
	defer { os.rmdir_all(root) or {} }
	path := os.join_path(root, 'vhttpd.toml')
	os.write_file(path, 'version=2\n[resources.db.wechat]\nkind="mysql"\n[engines.app]\nkind="vjsx"\nentry="app.mts"\nresources=["resource:db/wechat"]\n[engines.other]\nkind="vjsx"\nentry="app.mts"\nresources=["resource:db/wechat"]\n')!
	if _ := takeover_database_resources(path, 'app') {
		assert false
	}
}
