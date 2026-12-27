module application_catalog

import runtime_plan

fn test_shared_projection_preserves_grouping_and_flow() {
	plan := runtime_plan.RuntimePlan{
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
	snapshot := from_plan(plan)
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

fn test_builtin_instances_are_independent_of_module_and_site_group() {
	mut engines := map[string]runtime_plan.EnginePlan{}
	for id in ['site.dns','site.http'] {
		engines[id] = runtime_plan.EnginePlan{id:id,kind:'vjsx',options:runtime_plan.PlanOptions{strings:{'entry':'builtin:acme'}}}
	}
	engines['site'] = runtime_plan.EnginePlan{id:'site',kind:'vjsx'}
	view := from_plan(runtime_plan.RuntimePlan{engines:engines})
	assert view.apps.len == 3
	for instance in view.apps.filter(it.builtin_entry!='') {
		assert instance.engines.len==1
		assert instance.label==instance.engines[0].id
		assert instance.builtin_entry=='builtin:acme'
	}
	assert view.apps.filter(it.builtin_entry!='').len == 2
}

fn test_gateway_owns_both_listeners_even_when_tenant_routes_sort_first() {
	for id in ['edge', 'edge_http'] {
		ingress := runtime_plan.ResourceRef{ domain: .listener, id: id }
		plan := runtime_plan.RuntimePlan{
			engines: {
				'edge': runtime_plan.EnginePlan{
					id: 'edge'
					kind: 'vjsx'
					options: runtime_plan.PlanOptions{
						strings: {
							'entry': 'builtin:acme'
						}
					}
				}
			}
			pipelines: [
				runtime_plan.PipelinePlan{ id: 'edge.route0', group: 'site:tenant', ingress: ingress },
				runtime_plan.PipelinePlan{ id: id + '.unmatched', group: 'site:builtin:edge', ingress: ingress },
			]
		}
		builder := Builder.new(plan)
		assert builder.app_id_from_listener(id) == 'builtin:edge'
		assert builder.app_id_from_pipeline(plan.pipelines[0]) == 'tenant'
	}
}
