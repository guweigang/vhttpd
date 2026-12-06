module host

import app_bundle
import os
import time

fn test_include_removal_preserves_comments_other_tables_and_nested_bindings() ! {
	text := '# environment\nversion=2\ninclude = [\n "shared.toml", # shared\n "apps/alpha/component.toml",\n]\n\n[control]\ntoken="PRIVATE"\n'
	after := remove_include_entries(text, ['apps/alpha/component.toml'])!
	assert after.starts_with('# environment\nversion=2\ninclude = ["shared.toml"]\n')
	assert after.ends_with('\n[control]\ntoken="PRIVATE"\n')
	assert remove_include_entries(text, ['absent.toml'])! == text
	sources := {
		'/env/vhttpd.toml':               'version=2\ninclude=["bindings.toml","shared.toml"]\n'
		'/env/bindings.toml':             'include=["apps/alpha/component.toml"]\n'
		'/env/shared.toml':               'version=2\n'
		'/env/apps/alpha/component.toml': 'include=["nested/routes.toml"]\n'
	}
	identity := app_bundle.ApplicationIdentity{ installation_id: '11111111-1111-4111-a111-111111111111', component: 'alpha', entry: 'component.toml' }
	changes := uninstall_changes('/env/vhttpd.toml', sources, identity)!
	assert changes.len == 1
	assert changes[0].path == '/env/bindings.toml'
	assert changes[0].value == 'include = []\n'
	assert changes[0].original == sources['/env/bindings.toml']
	for invalid in ['../other', 'other/alpha', ''] {
		uninstall_changes('/env/vhttpd.toml', sources, app_bundle.ApplicationIdentity{ ...identity, component: invalid }) or { continue }
		assert false, 'unsafe component accepted'
	}
}

fn test_local_package_removal_blocks_default_and_preserves_archived_package() ! {
	root := os.join_path(os.real_path(os.temp_dir()), 'remove-packages-${os.getpid()}-${time.sys_mono_now()}')
	os.mkdir_all(root)!
	previous := os.getenv_opt('VHTTPD_DESKTOP_DATA_DIR')
	previous_binary := os.getenv_opt('VHTTPD_DESKTOP_BINARY')
	os.setenv('VHTTPD_DESKTOP_DATA_DIR', root, true)
	os.unsetenv('VHTTPD_DESKTOP_BINARY')
	defer {
		if value := previous {
			os.setenv('VHTTPD_DESKTOP_DATA_DIR', value, true)
		} else {
			os.unsetenv('VHTTPD_DESKTOP_DATA_DIR')
		}
		if value := previous_binary {
			os.setenv('VHTTPD_DESKTOP_BINARY', value, true)
		} else {
			os.unsetenv('VHTTPD_DESKTOP_BINARY')
		}
		os.rmdir_all(root) or {}
	}
	for name in ['active', 'unused'] {
		dir := root + '/runtimes/' + name
		os.mkdir_all(dir)!
		binary := dir + '/' + runtime_binary_name()
		os.write_file(binary, '#!/bin/sh\nexit 0\n')!
		os.chmod(binary, 0o700)!
	}
	save_runtime_selection(root + '/runtimes/active/' + runtime_binary_name())!
	mut manager := new_manager()
	mut rejected := false
	manager.remove_runtime('active', '', '') or { rejected = true }
	assert rejected && os.is_dir(root + '/runtimes/active')
	manager.remove_runtime('unused', '', '')!
	assert !os.exists(root + '/runtimes/unused')
	assert os.ls(root + '/removed-runtimes')!.len == 1
	assert installed_local_runtimes()!.map(it.id) == ['active']
}

fn test_failed_runtime_directory_move_keeps_original_tree() ! {
	root := os.join_path(os.real_path(os.temp_dir()), 'runtime-move-' + new_remote_id()!)
	os.mkdir(root)!
	defer { os.rmdir_all(root) or {} }
	source := os.join_path(root, 'old-runtime')
	os.mkdir(source)!
	binary := os.join_path(source, runtime_binary_name())
	os.write_file(binary, 'old runtime')!
	// A missing parent makes a rename fail. Copy-and-delete could instead
	// create the parent, copy the package and remove the original.
	destination := os.join_path(root, 'missing-parent', 'archived-runtime')
	move_runtime_directory(source, destination) or {
		assert os.read_file(binary)! == 'old runtime'
		assert !os.exists(destination)
		return
	}
	assert false, 'Runtime move unexpectedly created the destination parent'
}
