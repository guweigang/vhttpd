module host

import app_variables
import app_meta
import os

fn test_builtin_component_deployment_uses_target_binding_and_installation() ! {
	root := os.join_path(os.real_path(os.temp_dir()), 'acme-instance-' + app_meta.new_id()!)
	os.mkdir_all(root)!
	old := os.getenv_opt('VHTTPD_DESKTOP_DATA_DIR')
	os.setenv('VHTTPD_DESKTOP_DATA_DIR', root + '/data', true)
	defer {
		if value := old {
			os.setenv('VHTTPD_DESKTOP_DATA_DIR', value, true)
		} else {
			os.unsetenv('VHTTPD_DESKTOP_DATA_DIR')
		}
		os.rmdir_all(root) or {}
	}
	project := create_project(CreateProjectOptions{ name: 'environment', parent_dir: root, template: 'environment' })!
	mut manager := new_manager()
	manager.select_project(project)!
	site := create_application_source('site', 'pipeline', 0)!
	manager.preview_component(site, 'site')!
	manager.install_component(manager.component_preview.id, '')!
	mut ids := []string{}
	for name in ['certone', 'certtwo'] {
		source := create_application_source(name, 'gateway', 0, Gateway{
			zone:   'example.test'
			routes: [
				GatewayRoute{ domain: 'example.test', target: 'site' },
				GatewayRoute{ domain: 'example.test', path: '/api', target: 'site' },
			]
		})!
		editor := read_gateway(source.config_path, name)!
		assert editor.routes[0].path == '/api'
		editor.save([GatewayRoute{ domain: 'www.example.test', target: 'site' }])!
		assert read_gateway(source.config_path, name)!.routes[0].domain == 'www.example.test'
		manifest := app_meta.read(source.workdir)!
		assert manifest.credentials['dns'].kind == 'aliyun'
		assert !os.read_file(source.config_path)!.contains('dns_credentials')
		app_variables.apply_for_engine(project.config_path, '@environment', app_variables.Request{
			change: app_variables.Change{
				action:  'profile_create'
				name:    name
				profile: app_variables.Profile{
					kind:   'aliyun'
					values: {
						'accessKeyId':     name
						'accessKeySecret': 'test-only'
					}
				}
			}
		})!
		manager.preview_component(source, name)!
		assert manager.component_preview.missing_variables == ['credentials.dns']
		manager.install_component(manager.component_preview.id, '', {
			'credentials.dns': name
		})!
		workspace := configured_workspace(project.config_path)
		matches := workspace.applications.filter(it.label == name)
		assert matches.len == 1
		instance := matches[0]
		assert instance.builtin_entry == 'builtin:acme'
		assert instance.identity.app_id == manifest.id
		assert instance.identity.installation_id != ''
		assert instance.identity.installation_id !in ids
		ids << instance.identity.installation_id
		if name == 'certone' {
			assert !instance.engines.any(it.kind == 'proxy')
			assert instance.pipelines.any(it.egress == 'listener:site')
			mut current := read_gateway(source.config_path, name)!
			current.save([GatewayRoute{ domain: 'api.example.test', target: 'site' }])!
			manager.preview_component_target(source, name, instance.identity.installation_id)!
			assert manager.component_preview.missing_variables.len == 0
			manager.install_component(manager.component_preview.id, '')!
			installed := os.read_file(os.join_path(project.workdir, 'apps', name, 'component.toml'))!
			assert installed.contains('api.example.test')
			assert !installed.contains('www.example.test')
		}
	}
	for name in ['certone', 'certtwo'] {
		store := app_variables.for_engine(project.config_path, name)!
		assert store.credentials('dns')!['accessKeyId'] == name
	}
	manager.uninstall_application('builtin:certone', ids[0], '')!
	assert configured_workspace(project.config_path).applications.filter(it.builtin_entry != '').map(it.label) == ['certtwo']
}

fn test_gateway_template_matches_runtime_fixture_and_rejects_unsafe_routes() ! {
	g := Gateway{
		zone:          'example.test'
		provider:      'acme-dns'
		redirect_port: 18080
		routes:        [
			GatewayRoute{ domain: 'example.test', target: 'site' },
			GatewayRoute{ domain: 'example.test', path: '/api', target: 'api' },
			GatewayRoute{ domain: 'one.example.test', target: 'api' },
		]
	}
	text, _ := g.component('acme', 18443)!
	assert text == os.read_file(os.join_path(os.dir(@FILE), '../../tests/e2e/gateway.toml'))!
	assert !text.contains('kind = "proxy"')
	assert text.contains('egress = "listener:api"')
	mut mixed := g.routes.clone()
	mixed << GatewayRoute{ domain: 'other.example.test', external: true, target: 'https://remote.example.org' }
	rendered := gateway_rules('acme', g.zone, 18443, 18080, mixed)!
	assert rendered.contains('upstream = "https://remote.example.org"')
	assert rendered.contains('egress = "listener:site"')
	assert !rendered.contains('upgrade =')
	tmp := os.join_path(os.temp_dir(), app_meta.new_id()! + '.toml')
	defer { os.rm(tmp) or {} }
	header := text.all_before(gateway_marker)
	os.write_file(tmp, header + render_gateway_rules('acme', g.zone, 18443, 18080, g.routes, true)!)!
	legacy := read_gateway(tmp, 'acme')!
	legacy.save(legacy.routes)!
	assert os.read_file(tmp)! == text
	os.write_file(tmp, header + rendered)!
	mixed_editor := read_gateway(tmp, 'acme')!
	assert mixed_editor.routes.any(it.external && it.target == 'https://remote.example.org')
	for route in [
		GatewayRoute{ domain: 'two.one.example.test', target: 'site' },
		GatewayRoute{ domain: 'other.test', target: 'site' },
		GatewayRoute{ domain: 'example.test', target: 'acme' },
		GatewayRoute{ domain: 'example.test', path: '/api/*', target: 'site' },
		GatewayRoute{ domain: 'EXAMPLE.TEST', path: '/api/', target: 'site' },
	] {
		mut routes := g.routes.clone()
		routes << route
		gateway_rules('acme', g.zone, 18443, 18080, routes) or { continue }
		assert false, route.str()
	}

	welcome_gateway := Gateway{
		zone:                        'vman.pub'
		provider:                    'tencentcloud'
		resolver_url:                'https://dns.alidns.com/resolve'
		propagation_timeout_seconds: '660'
		public_access:               true
		production:                  true
		redirect_port:               80
	}
	welcome_toml, _ := welcome_gateway.component('gateway', 443)!
	assert welcome_toml.contains('dns_resolver_url = "https://dns.alidns.com/resolve"')
	assert welcome_toml.contains('dns_propagation_timeout_seconds = "660"')
	assert welcome_toml.contains('options.preset = "welcome"')
	assert welcome_toml.contains('egress = "adapter:gateway/welcome"')
	os.write_file(tmp, welcome_toml)!
	welcome_editor := read_gateway(tmp, 'gateway')!
	assert welcome_editor.routes.len == 1
	assert !welcome_editor.routes[0].external
	assert welcome_editor.routes[0].domain == 'vman.pub'
	assert welcome_editor.routes[0].path == '/'
	assert welcome_editor.routes[0].target == gateway_welcome_target
	welcome_editor.save(welcome_editor.routes)!
	assert os.read_file(tmp)! == welcome_toml
}
