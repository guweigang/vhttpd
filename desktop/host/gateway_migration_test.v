module host

import app_bundle
import app_meta
import crypto.sha256
import json2 as json
import os
import toml

fn test_migrate_deployed_gateway_without_source_via_remote_wire_payload() ! {
	for reencoded in [false, true] {
		root := os.join_path(os.real_path(os.temp_dir()), 'gateway-migrate-' + app_meta.new_id()!)
		dir := root + '/apps/gateway'
		os.mkdir_all(dir + '/.runtime')!
		defer { os.rmdir_all(root) or {} }
		from := Gateway{
			zone:          'example.test'
			public_access: true
			redirect_port: 18080
			routes:        [app_bundle.GatewayRoute{ domain: 'example.test', external: true, target: 'https://upstream.example.org' }]
		}
		original, requirement := from.component('gateway', 18443)!
		entry := if reencoded {
			app_bundle.encode_config(toml.parse_text(original)!.to_any().as_map())!
		} else {
			original
		}
		meta := app_meta.Manifest{ id: app_meta.new_id()!, name: 'gateway', version: '0.1.0', credentials: {
			'dns': requirement
		} }
		app_text := json.encode(meta)
		record := app_bundle.Installation{
			id:        app_meta.new_id()!
			app_id:    meta.id
			component: 'gateway'
			entry:     'apps/gateway/component.toml'
			version:   meta.version
			engines:   ['gateway']
			files:     [
				app_bundle.OwnedFile{ path: 'apps/gateway/component.toml', hash: sha256.hexhash(entry) },
				app_bundle.OwnedFile{ path: 'apps/gateway/app.json', hash: sha256.hexhash(app_text) },
			]
		}
		config := root + '/vhttpd.toml'
		os.write_file(config, 'version=2\ninclude=["apps/gateway/component.toml"]\n')!
		os.write_file(dir + '/app.json', app_text)!
		os.write_file(dir + '/component.toml', entry)!
		os.write_file(dir + '/.vhttpd-installation.json', json.encode(record))!
		os.write_file(dir + '/.runtime/tls.pem', 'untouched')!
		identity := app_bundle.engine_identity(config, 'gateway')!
		view := app_bundle.gateway_snapshot(config, identity)!
		assert view.migrate
		assert view.routes == from.routes
		change := Project{ gateway_change: app_bundle.GatewayChange{ app_id: meta.id, revision: view.revision, routes: view.routes } }
		payload := deployment_payload_target(change, 'a'.repeat(24), 'gateway', record.id)!
		wire := json.encode(app_bundle.Payload{ ...payload, fingerprint: '' })
		assert !wire.contains('dns_provider') && !wire.contains('tls.pem')
		decoded := json.decode[app_bundle.Payload](wire)!
		preview := app_bundle.compose_component(decoded, config)!
		assert preview.files == app_bundle.compose_component(decoded, config)!.files
		assert !os.exists(dir + '/gateway.routes.toml')
		assert os.read_file(dir + '/component.toml')! == entry
		app_bundle.materialize(preview, root)!
		after := app_bundle.gateway_snapshot(config, identity)!
		assert !after.migrate && after.routes == view.routes
		assert after.port == 18443 && after.redirect == 18080
		assert app_bundle.read_installation(root, 'gateway')!.id == record.id
		assert os.read_file(dir + '/.runtime/tls.pem')! == 'untouched'
		assert os.read_file(dir + '/app.json')! == app_text
		assert configured_workspace(config).applications.any(it.gateway.routes == view.routes)
		// A client that can read but cannot represent the timeout must not erase it.
		timed := app_bundle.GatewayRoute{ ...after.routes[0], read_timeout_ms: 90000 }
		set_timeout := app_bundle.gateway_payload('c'.repeat(24), 'gateway', record.id, app_bundle.GatewayChange{
			app_id: meta.id
			revision: after.revision
			timeout_options: true
			routes: [timed]
		})!
		app_bundle.materialize(app_bundle.compose_component(set_timeout, config)!, root)!
		with_timeout := app_bundle.gateway_snapshot(config, identity)!
		assert with_timeout.routes == [timed]
		legacy := app_bundle.GatewayChange{ app_id: meta.id, revision: with_timeout.revision, routes: after.routes }
		old_request := app_bundle.gateway_payload('d'.repeat(24), 'gateway', record.id, legacy)!
		mut reason := ''
		app_bundle.compose_component(old_request, config) or { reason = err.msg() }
		assert reason == app_bundle.gateway_timeout_upgrade
		assert app_bundle.gateway_snapshot(config, identity)!.revision == with_timeout.revision
		clear := app_bundle.gateway_payload('e'.repeat(24), 'gateway', record.id,
			app_bundle.GatewayChange{ ...legacy, timeout_options: true })!
		app_bundle.materialize(app_bundle.compose_component(clear, config)!, root)!
		assert app_bundle.gateway_snapshot(config, identity)!.routes == after.routes
		// A tracked extension is inspectable but may not be dropped by a client
		// that ignores the read_only flag. Untracked edits still fail the hash check.
		route_file := dir + '/gateway.routes.toml'
		custom := os.read_file(route_file)!.replace('preserve_host = true', 'preserve_host = true\nfuture_setting = 42')
		os.write_file(route_file, custom)!
		installed := app_bundle.read_installation(root, 'gateway')!
		mut tracked := installed.files.clone()
		for i, owned in tracked {
			if owned.path.ends_with('/gateway.routes.toml') {
				tracked[i] = app_bundle.OwnedFile{ ...owned, hash: sha256.hexhash(custom) }
			}
		}
		os.write_file(dir + '/.vhttpd-installation.json', json.encode(app_bundle.Installation{ ...installed, files: tracked }))!
		snapshot := app_bundle.gateway_snapshot(config, identity)!
		assert snapshot.read_only && snapshot.routes == view.routes
		update := app_bundle.gateway_payload('b'.repeat(24), 'gateway', record.id, app_bundle.GatewayChange{
			app_id: meta.id
			revision: snapshot.revision
			routes: [app_bundle.GatewayRoute{domain:'example.test',target:gateway_welcome_target}]
		})!
		mut blocked := false
		app_bundle.compose_component(update, config) or { blocked = err.msg() == 'gateway_custom_routes' }
		assert blocked
		assert os.read_file(route_file)! == custom
		os.write_file(dir + '/gateway.routes.toml', 'manual edit')!
		mut rejected := false
		app_bundle.gateway_snapshot(config, identity) or { rejected = err.msg() == 'application_source_modified' }
		assert rejected
	}
}
