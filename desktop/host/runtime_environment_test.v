module host

import os
import time

fn test_workbench_loads_local_credentials_and_preserves_process_overrides() ! {
	root := os.join_path(os.temp_dir(), 'workbench-runtime-env-${os.getpid()}-${time.ticks()}')
	os.mkdir_all(root)!
	defer { os.rmdir_all(root) or {} }
	loaded := 'VHTTPD_TEST_RUNTIME_ENV_LOADED'
	override := 'VHTTPD_TEST_RUNTIME_ENV_OVERRIDE'
	defer {
		os.unsetenv(loaded)
		os.unsetenv(override)
	}
	os.unsetenv(loaded)
	os.setenv(override, 'process-fixture', true)
	load_local_runtime_environment(root)!
	assert os.getenv_opt(loaded) == none

	path := os.join_path(root, 'runtime-environment.json')
	os.write_file(path, '{"VHTTPD_TEST_RUNTIME_ENV_LOADED":"file-fixture","invalid-key":"ignored"}')!
	mut rejected := false
	load_local_runtime_environment(root) or { rejected = true }
	assert rejected
	assert os.getenv_opt(loaded) == none

	os.write_file(path, '{"VHTTPD_TEST_RUNTIME_ENV_LOADED":"file-fixture","VHTTPD_TEST_RUNTIME_ENV_OVERRIDE":"file-override"}')!
	load_local_runtime_environment(root)!
	assert os.getenv(loaded) == 'file-fixture'
	assert os.getenv(override) == 'process-fixture'
}
