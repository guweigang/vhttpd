module main

import runtime_plan
import app_bundle
import app_meta
import config
import json2 as json
import os

fn test_admin_apps_snapshot_groups_apps_and_pipeline_flow() {
	app := App{
		DataPlaneRuntime: DataPlaneRuntime{
			plan: runtime_plan.RuntimePlan{
				listeners: {
					'web': runtime_plan.ListenerPlan{
						id:        'web'
						protocol:  'http'
						transport: 'tcp'
						host:      '127.0.0.1'
						port:      8080
					}
				}
				resources: {
					'db/wordpress': runtime_plan.ResourcePlan{
						id:       'db/wordpress'
						category: 'db'
						kind:     'mysql'
					}
				}
				engines:   {
					'wordpress/php': runtime_plan.EnginePlan{
						id:        'wordpress/php'
						kind:      'php-worker'
						resources: [runtime_plan.ResourceRef{ domain: .resource, id: 'db/wordpress' }]
					}
				}
				adapters:  {
					'wordpress-worker': runtime_plan.AdapterPlan{
						id:     'wordpress-worker'
						kind:   'http-handler'
						engine: runtime_plan.ResourceRef{ domain: .engine, id: 'wordpress/php' }
					}
				}
				policies:  {
					'cache/front-page': runtime_plan.PolicyPlan{
						id:       'cache/front-page'
						category: 'cache'
						kind:     'cache'
					}
				}
				pipelines: [
					runtime_plan.PipelinePlan{
						id:       'wordpress.front-page'
						group:    'wordpress.dynamic.worker'
						ingress:  runtime_plan.ResourceRef{ domain: .listener, id: 'web' }
						match:    runtime_plan.MatchPlan{
							paths: ['/', '/index.php']
						}
						policies: [runtime_plan.ResourceRef{ domain: .policy, id: 'cache/front-page' }]
						egress:   runtime_plan.ResourceRef{ domain: .adapter, id: 'wordpress-worker' }
					},
				]
			}
		}
	}
	snapshot := app.admin_apps_snapshot()
	assert snapshot.counts['apps'] == 1
	assert snapshot.counts['listeners'] == 1
	assert snapshot.counts['pipelines'] == 1
	assert snapshot.apps[0].id == 'wordpress'
	assert snapshot.apps[0].kind == 'wordpress'
	assert snapshot.apps[0].listeners[0].port == 8080
	assert snapshot.apps[0].pipelines[0].flow == [
		'listener:web',
		'pipeline:wordpress.front-page',
		'policy:cache/front-page',
		'adapter:wordpress-worker',
		'engine:wordpress/php',
		'resource:db/wordpress',
	]
}

fn test_admin_gateway_reports_target_routes_without_private_files() ! {
	root := os.join_path(os.real_path(os.temp_dir()), 'gateway-admin-' + app_meta.new_id()!)
	dir := root + '/source'
	env := root + '/environment'
	os.mkdir_all(dir)!
	defer { os.rmdir_all(root) or {} }
	os.mkdir_all(env)!
	path := env + '/vhttpd.toml'
	os.write_file(path, 'version=2\n')!
	header := os.read_file(os.join_path(os.dir(@FILE), '../tests/e2e/gateway.toml'))!.all_before(app_bundle.gateway_marker)
	rules := app_bundle.render_gateway_rules('acme', 'example.test', 18443, 18080, [], false)!
	os.write_file(dir + '/component.toml', header + rules)!
	meta := app_meta.Manifest{ id: app_meta.new_id()!, name: 'acme', version: '0.1.0', credentials: {
		'dns': app_meta.CredentialRequirement{ kind: 'acme-dns', required: true }
	} }
	os.write_file(dir + '/app.json', json.encode(meta))!
	payload := app_bundle.collect_component(dir, dir + '/component.toml', 'a'.repeat(24), 'acme')!
	app_bundle.materialize(app_bundle.compose_component(payload, path)!, env)!
	app := App{ DataPlaneRuntime: DataPlaneRuntime{ plan: config.load_runtime_plan_file(path)! } }
	snapshot := app.admin_apps_snapshot()
	gateways := snapshot.apps.filter(it.builtin_entry == 'builtin:acme')
	assert gateways.len == 1
	assert gateways[0].gateway.revision.len == 64
	assert gateways[0].gateway.routes[0].target == app_bundle.gateway_welcome_target
	body := json.encode(snapshot)
	assert !body.contains('dns_provider') && !body.contains('tls.pem')
}
