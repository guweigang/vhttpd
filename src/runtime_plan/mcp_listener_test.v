module runtime_plan

fn test_mcp_only_listener_resolves_vjsx_and_its_database() {
	plan := RuntimePlan{
		engines:   {
			'app': EnginePlan{ id: 'app', kind: 'vjsx', resources: [parse_ref('resource:db/tasks')!] }
		}
		resources: {
			'db/tasks': ResourcePlan{ id: 'db/tasks', category: 'db', kind: 'pgsql' }
		}
		adapters:  {
			'api': AdapterPlan{ id: 'api', kind: 'mcp', engine: parse_ref('engine:app')! }
		}
		pipelines: [PipelinePlan{ id: 'tools', ingress: parse_ref('listener:web')!, egress: parse_ref('adapter:api')! }]
	}
	assert plan.listener_fallback_engine('web')?.id == 'app'
	assert plan.listener_resource('web', 'db')?.kind == 'pgsql'
	assert plan.listener_fallback_engine('other') == none
}
