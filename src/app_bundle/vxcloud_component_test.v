module app_bundle

import os

fn test_vxcloud_example_is_a_valid_installable_component_bundle() ! {
	repo_root := os.real_path(os.join_path(@FILE, '..', '..', '..'))
	source := os.join_path(repo_root, 'examples', 'vxcloud')
	entry := os.join_path(source, 'component.toml')
	payload := collect_component(source, entry, '0123456789abcdef01234567', 'vxcloud')!
	assert payload.component_id == 'vxcloud'
	assert payload.component_entry == 'apps/vxcloud/component.toml'
	assert payload.files.any(it.path == 'apps/vxcloud/app.json')
	assert payload.files.any(it.path == 'apps/vxcloud/app.mts')
	assert payload.files.any(it.path == 'apps/vxcloud/component.toml')
	assert payload.files.any(it.path == 'apps/vxcloud/console/index.html')
	// Host reference toml must not be bundled into the component configs.
	assert !payload.files.any(it.path.ends_with('host-example.vhttpd.toml'))
}
