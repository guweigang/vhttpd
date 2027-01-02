module main

import app_bundle
import os

fn main() {
	name := if os.args.len > 3 { os.args[3] } else { 'vmanauth' }
	src := os.real_path(os.args[1])
	dst := os.real_path(os.args[2])
	os.mkdir_all(dst)!
	entry := dst + '/vhttpd.toml'
	os.write_file(entry, 'version = 2\n[server]\npid_file = "test.pid"\n[observability]\nevent_log = "events.ndjson"\n')!
	bundle := app_bundle.collect_component(src, src + '/component.toml', 'b'.repeat(24), name)!
	combined := app_bundle.compose_component(bundle, entry)!
	app_bundle.materialize(combined, dst)!
	assert app_bundle.read_installation(dst, name)!.id == app_bundle.engine_identity(entry, name)!.installation_id
}
