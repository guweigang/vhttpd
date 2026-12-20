module main

import config
import executor
import json2 as json
import os
import provider
import runtime_plan
import server_lifecycle

fn test_runtime_plan_with_projection_diagnostics_appends_to_runtime_visible_plan() {
	plan := runtime_plan.RuntimePlan{
		diagnostics: [
			runtime_plan.PlanDiagnostic{
				severity: 'info'
				code:     'compiled'
				path:     'source'
				message:  'compiled'
			},
		]
		listeners:   {
			'web': runtime_plan.ListenerPlan{
				id:       'web'
				protocol: 'http'
			}
		}
		adapters:    {
			'ws': runtime_plan.AdapterPlan{
				id:   'ws'
				kind: 'websocket'
			}
		}
		pipelines:   [
			runtime_plan.PipelinePlan{
				id:      'ws-on-http'
				ingress: runtime_plan.ResourceRef{
					domain: .listener
					id:     'web'
				}
				egress:  runtime_plan.ResourceRef{
					domain: .adapter
					id:     'ws'
				}
			},
		]
	}

	runtime_visible_plan := runtime_plan_with_projection_diagnostics(plan)
	assert runtime_visible_plan.diagnostics.len == 4
	assert runtime_visible_plan.diagnostics[0].code == 'compiled'
	assert runtime_visible_plan.diagnostics[1].code == 'pipeline_capability_mismatch'
	assert runtime_visible_plan.diagnostics[1].path == 'pipelines.ws-on-http'

	encoded := json.encode(runtime_visible_plan, escape_unicode: true, time_as_unix: true)
	assert encoded.contains('"diagnostics"')
	assert encoded.contains('"pipeline_capability_mismatch"')
	assert encoded.contains('"pipelines.ws-on-http"')
}

fn test_runtime_plan_with_projection_diagnostics_is_idempotent() {
	plan := runtime_plan.RuntimePlan{
		listeners: {
			'web': runtime_plan.ListenerPlan{
				id:       'web'
				protocol: 'http'
			}
		}
		adapters:  {
			'ws': runtime_plan.AdapterPlan{
				id:   'ws'
				kind: 'websocket'
			}
		}
		pipelines: [
			runtime_plan.PipelinePlan{
				id:      'ws-on-http'
				ingress: runtime_plan.ResourceRef{
					domain: .listener
					id:     'web'
				}
				egress:  runtime_plan.ResourceRef{
					domain: .adapter
					id:     'ws'
				}
			},
		]
	}

	once := runtime_plan_with_projection_diagnostics(plan)
	twice := runtime_plan_with_projection_diagnostics(once)

	assert once.diagnostics.len == 3
	assert twice.diagnostics.len == once.diagnostics.len
	assert twice.diagnostics.map(it.message) == once.diagnostics.map(it.message)
}

fn test_build_engine_runtime_from_v2_plan_keeps_plain_named_additional_engines() {
	repo_root := os.real_path(os.join_path(os.dir(@FILE), '..'))
	config_file := os.join_path(repo_root, 'examples', 'wordpress', 'vhttpd-v2.toml')
	plan := config.load_runtime_plan_file(config_file) or { panic(err) }
	routes := runtime_routes_from_plan(plan, 'web')
	cfg := config.default_vhttpd_config()
	executor_plan := executor.LogicExecutorRuntimePlan.resolve_from_plan([]string{}, cfg, plan,
		'web') or { panic(err) }

	engine_runtime := build_engine_runtime_with_diagnostics_from_plan(cfg, executor_plan, plan,
		'web', routes, server_lifecycle.AppRuntimeBuildConfig{
		plan_listener_id: 'web'
		workdir:          repo_root
	}).runtime

	cgi := engine_runtime.additional['php-cgi'] or { panic('missing php-cgi worker') }
	assert cgi.logic_executor.kind() == 'php-cgi'
	assert cgi.worker_backend.cmd.contains('php-cgi')
	assert cgi.worker_backend.sockets.len > 0
}

fn test_build_engine_runtime_keeps_distinct_v2_completion_engines_with_same_executor_kind() {
	repo_root := os.real_path(os.join_path(os.dir(@FILE), '..'))
	vjsx_entry := os.join_path(repo_root, 'examples', 'vjsx', 'api-demo-handler.mts')
	plan := runtime_plan.RuntimePlan{
		listeners:  {
			'web': runtime_plan.ListenerPlan{
				id:       'web'
				protocol: 'http'
			}
		}
		engines:    {
			'upload-a/vjsx': runtime_plan.EnginePlan{
				id:      'upload-a/vjsx'
				kind:    'vjsx'
				options: runtime_plan.PlanOptions{
					strings: {
						'entry': vjsx_entry
					}
					ints:    {
						'thread_count':    1
						'read_timeout_ms': 222
					}
				}
			}
			'upload-b/vjsx': runtime_plan.EnginePlan{
				id:      'upload-b/vjsx'
				kind:    'vjsx'
				options: runtime_plan.PlanOptions{
					strings: {
						'entry': vjsx_entry
					}
					ints:    {
						'thread_count': 2
					}
				}
			}
		}
		adapters:   {
			'upload-a':     runtime_plan.AdapterPlan{
				id:      'upload-a'
				kind:    'upload'
				options: runtime_plan.PlanOptions{
					strings: {
						'root':               '/tmp/upload-a'
						'completed_pipeline': 'pipeline:upload-a.completed'
					}
				}
			}
			'upload-b':     runtime_plan.AdapterPlan{
				id:      'upload-b'
				kind:    'upload'
				options: runtime_plan.PlanOptions{
					strings: {
						'root':               '/tmp/upload-b'
						'completed_pipeline': 'pipeline:upload-b.completed'
					}
				}
			}
			'upload-event': runtime_plan.AdapterPlan{
				id:   'upload-event'
				kind: 'event-ingress'
			}
		}
		transforms: {
			'upload-a/completed': runtime_plan.TransformPlan{
				id:     'upload-a/completed'
				kind:   'vjsx'
				engine: runtime_plan.ResourceRef{
					domain: .engine
					id:     'upload-a/vjsx'
				}
			}
			'upload-b/completed': runtime_plan.TransformPlan{
				id:     'upload-b/completed'
				kind:   'vjsx'
				engine: runtime_plan.ResourceRef{
					domain: .engine
					id:     'upload-b/vjsx'
				}
			}
		}
		pipelines:  [
			runtime_plan.PipelinePlan{
				id:      'upload-a'
				ingress: runtime_plan.ResourceRef{
					domain: .listener
					id:     'web'
				}
				egress:  runtime_plan.ResourceRef{
					domain: .adapter
					id:     'upload-a'
				}
			},
			runtime_plan.PipelinePlan{
				id:         'upload-a.completed'
				ingress:    runtime_plan.ResourceRef{
					domain: .adapter
					id:     'upload-event'
				}
				transforms: [
					runtime_plan.ResourceRef{
						domain: .transform
						id:     'upload-a/completed'
					},
				]
				egress:     runtime_plan.ResourceRef{
					domain: .terminal
					id:     'ack'
				}
			},
			runtime_plan.PipelinePlan{
				id:      'upload-b'
				ingress: runtime_plan.ResourceRef{
					domain: .listener
					id:     'web'
				}
				egress:  runtime_plan.ResourceRef{
					domain: .adapter
					id:     'upload-b'
				}
			},
			runtime_plan.PipelinePlan{
				id:         'upload-b.completed'
				ingress:    runtime_plan.ResourceRef{
					domain: .adapter
					id:     'upload-event'
				}
				transforms: [
					runtime_plan.ResourceRef{
						domain: .transform
						id:     'upload-b/completed'
					},
				]
				egress:     runtime_plan.ResourceRef{
					domain: .terminal
					id:     'ack'
				}
			},
		]
	}
	cfg := config.default_vhttpd_config()
	executor_plan := executor.LogicExecutorRuntimePlan.resolve_from_plan([]string{}, cfg, plan,
		'web') or { panic(err) }
	routes := runtime_routes_from_plan(plan, 'web')

	engine_runtime := build_engine_runtime_with_diagnostics_from_plan(cfg, executor_plan, plan,
		'web', routes, server_lifecycle.AppRuntimeBuildConfig{
		worker_read_timeout_ms: 777
	}).runtime

	assert 'upload-a/vjsx' in engine_runtime.additional
	assert 'upload-b/vjsx' in engine_runtime.additional
	assert 'vjsx' !in engine_runtime.additional
	upload_a := engine_runtime.additional['upload-a/vjsx'] or { panic('missing upload-a/vjsx') }
	upload_b := engine_runtime.additional['upload-b/vjsx'] or { panic('missing upload-b/vjsx') }
	assert upload_a.logic_executor.kind() == 'vjsx'
	assert upload_b.logic_executor.kind() == 'vjsx'
	assert upload_a.worker_backend.read_timeout_ms == 222
	assert upload_b.worker_backend.read_timeout_ms == 777
}

fn test_build_engine_runtime_ignores_legacy_upload_completion_handler_for_v2_plan() {
	plan := runtime_plan.RuntimePlan{
		listeners: {
			'web': runtime_plan.ListenerPlan{
				id:       'web'
				protocol: 'http'
			}
		}
		engines:   {
			'events/vjsx': runtime_plan.EnginePlan{
				id:   'events/vjsx'
				kind: 'vjsx'
			}
		}
		adapters:  {
			'upload': runtime_plan.AdapterPlan{
				id:   'upload'
				kind: 'upload'
			}
		}
		pipelines: [
			runtime_plan.PipelinePlan{
				id:      'upload'
				ingress: runtime_plan.ResourceRef{
					domain: .listener
					id:     'web'
				}
				egress:  runtime_plan.ResourceRef{
					domain: .adapter
					id:     'upload'
				}
			},
		]
	}
	cfg := config.default_vhttpd_config()
	executor_plan := executor.LogicExecutorRuntimePlan.resolve_from_plan([]string{}, cfg, plan,
		'web') or { panic(err) }
	result := build_engine_runtime_with_diagnostics_from_plan(cfg, executor_plan, plan, 'web', [
		RuntimeRouteRule{
			executor:     'upload'
			on_completed: 'vjsx:uploads.completed'
		},
	], server_lifecycle.AppRuntimeBuildConfig{})

	assert result.runtime.additional.len == 0
	assert result.diagnostics.len == 0
}

fn test_build_engine_runtime_records_additional_engine_diagnostics() {
	plan := runtime_plan.RuntimePlan{
		listeners: {
			'web': runtime_plan.ListenerPlan{
				id:       'web'
				protocol: 'http'
			}
		}
		engines:   {
			'app':    runtime_plan.EnginePlan{
				id:   'app'
				kind: 'php-worker'
			}
			'broken': runtime_plan.EnginePlan{
				id:   'broken'
				kind: 'not-a-real-executor'
			}
		}
		adapters:  {
			'app':    runtime_plan.AdapterPlan{
				id:     'app'
				kind:   'http-handler'
				engine: runtime_plan.ResourceRef{
					domain: .engine
					id:     'app'
				}
			}
			'broken': runtime_plan.AdapterPlan{
				id:     'broken'
				kind:   'http-handler'
				engine: runtime_plan.ResourceRef{
					domain: .engine
					id:     'broken'
				}
			}
		}
		pipelines: [
			runtime_plan.PipelinePlan{
				id:      'site/app'
				ingress: runtime_plan.ResourceRef{
					domain: .listener
					id:     'web'
				}
				egress:  runtime_plan.ResourceRef{
					domain: .adapter
					id:     'app'
				}
			},
			runtime_plan.PipelinePlan{
				id:      'site/broken'
				ingress: runtime_plan.ResourceRef{
					domain: .listener
					id:     'web'
				}
				egress:  runtime_plan.ResourceRef{
					domain: .adapter
					id:     'broken'
				}
			},
		]
	}
	cfg := config.default_vhttpd_config()
	executor_plan := executor.LogicExecutorRuntimePlan.resolve_from_plan([]string{}, cfg, plan,
		'web') or { panic(err) }
	routes := runtime_routes_from_plan(plan, 'web')

	result := build_engine_runtime_with_diagnostics_from_plan(cfg, executor_plan, plan, 'web',
		routes, server_lifecycle.AppRuntimeBuildConfig{})

	assert 'broken' !in result.runtime.additional
	assert result.diagnostics.len == 1
	assert result.diagnostics[0].severity == 'error'
	assert result.diagnostics[0].code == 'additional_engine_runtime_failed'
	assert result.diagnostics[0].path == 'engines.broken'
	assert result.diagnostics[0].message.contains('unsupported executor kind: not-a-real-executor')

	app := build_app_runtime(provider.ProviderRuntimeSettings{}, executor_plan, cfg, plan, server_lifecycle.AppRuntimeBuildConfig{
		plan_listener_id: 'web'
	})
	assert app.plan.diagnostics.any(it.code == 'additional_engine_runtime_failed'
		&& it.path == 'engines.broken')
	assert app.protocols.runtime_plan_json.contains('"additional_engine_runtime_failed"')
}

fn test_build_app_runtime_records_relay_runtime_diagnostics() {
	plan := runtime_plan.RuntimePlan{
		listeners: {
			'web': runtime_plan.ListenerPlan{
				id:       'web'
				protocol: 'http'
			}
		}
		engines:   {
			'app': runtime_plan.EnginePlan{
				id:   'app'
				kind: 'php-worker'
			}
		}
		adapters:  {
			'app': runtime_plan.AdapterPlan{
				id:     'app'
				kind:   'http-handler'
				engine: runtime_plan.ResourceRef{
					domain: .engine
					id:     'app'
				}
			}
		}
		pipelines: [
			runtime_plan.PipelinePlan{
				id:      'site/app'
				ingress: runtime_plan.ResourceRef{
					domain: .listener
					id:     'web'
				}
				egress:  runtime_plan.ResourceRef{
					domain: .adapter
					id:     'app'
				}
			},
		]
		relays:    {
			'bad': runtime_plan.RelayPlan{
				id:      'bad'
				mode:    'agent'
				options: runtime_plan.PlanOptions{
					strings: {
						'node_id': 'node-1'
					}
				}
			}
		}
	}
	relay_build := relay_runtime_with_diagnostics_from_plan(plan)
	assert relay_build.runtime.descriptors.len == 0
	assert relay_build.diagnostics.len == 1
	assert relay_build.diagnostics[0].code == 'relay_runtime_failed'
	assert relay_build.diagnostics[0].path == 'relays'
	assert relay_build.diagnostics[0].message.contains('relay_descriptor_agent_missing_url:bad')

	cfg := config.default_vhttpd_config()
	executor_plan := executor.LogicExecutorRuntimePlan.resolve_from_plan([]string{}, cfg, plan,
		'web') or { panic(err) }
	app := build_app_runtime(provider.ProviderRuntimeSettings{}, executor_plan, cfg, plan, server_lifecycle.AppRuntimeBuildConfig{
		plan_listener_id: 'web'
	})
	assert app.plan.diagnostics.any(it.code == 'relay_runtime_failed')
	assert app.protocols.runtime_plan_json.contains('"relay_runtime_failed"')
}

fn test_build_app_runtime_records_route_projection_diagnostics() {
	plan := runtime_plan.RuntimePlan{
		listeners: {
			'web': runtime_plan.ListenerPlan{
				id:       'web'
				protocol: 'http'
			}
		}
		adapters:  {
			'hello': runtime_plan.AdapterPlan{
				id:      'hello'
				kind:    'fixed-response'
				options: runtime_plan.PlanOptions{
					strings: {
						'status': '200'
						'body':   'ok'
					}
				}
			}
		}
		pipelines: [
			runtime_plan.PipelinePlan{
				id:      'site/bad-regexp'
				ingress: runtime_plan.ResourceRef{
					domain: .listener
					id:     'web'
				}
				match:   runtime_plan.MatchPlan{
					path_regexp: '('
				}
				egress:  runtime_plan.ResourceRef{
					domain: .adapter
					id:     'hello'
				}
			},
		]
	}
	cfg := config.default_vhttpd_config()
	executor_plan := executor.LogicExecutorRuntimePlan.resolve_from_plan([]string{}, cfg, plan,
		'web') or { panic(err) }
	app := build_app_runtime(provider.ProviderRuntimeSettings{}, executor_plan, cfg, plan, server_lifecycle.AppRuntimeBuildConfig{
		plan_listener_id: 'web'
	})

	assert app.pipelines.http.rules.len == 0
	assert app.plan.diagnostics.any(it.code == 'runtime_route_invalid_path_regexp'
		&& it.path == 'pipelines.site/bad-regexp.match.path_regexp')
	assert app.protocols.runtime_plan_json.contains('"runtime_route_invalid_path_regexp"')
}

fn test_build_app_runtime_records_missing_route_reference_diagnostics() {
	plan := runtime_plan.RuntimePlan{
		listeners: {
			'web': runtime_plan.ListenerPlan{
				id:       'web'
				protocol: 'http'
			}
		}
		adapters:  {
			'hello': runtime_plan.AdapterPlan{
				id:      'hello'
				kind:    'fixed-response'
				options: runtime_plan.PlanOptions{
					strings: {
						'status': '200'
						'body':   'ok'
					}
				}
			}
		}
		pipelines: [
			runtime_plan.PipelinePlan{
				id:         'site/missing-refs'
				ingress:    runtime_plan.ResourceRef{
					domain: .listener
					id:     'web'
				}
				transforms: [
					runtime_plan.ResourceRef{
						domain: .transform
						id:     'missing-rewrite'
					},
				]
				policies:   [
					runtime_plan.ResourceRef{
						domain: .policy
						id:     'missing-cache'
					},
				]
				egress:     runtime_plan.ResourceRef{
					domain: .adapter
					id:     'hello'
				}
			},
		]
	}
	cfg := config.default_vhttpd_config()
	executor_plan := executor.LogicExecutorRuntimePlan.resolve_from_plan([]string{}, cfg, plan,
		'web') or { panic(err) }
	app := build_app_runtime(provider.ProviderRuntimeSettings{}, executor_plan, cfg, plan, server_lifecycle.AppRuntimeBuildConfig{
		plan_listener_id: 'web'
	})

	assert app.pipelines.http.rules.len == 1
	assert app.plan.diagnostics.any(it.code == 'runtime_route_missing_transform'
		&& it.path == 'pipelines.site/missing-refs.transforms'
		&& it.message.contains('transform:missing-rewrite'))
	assert app.plan.diagnostics.any(it.code == 'runtime_route_missing_policy'
		&& it.path == 'pipelines.site/missing-refs.policies'
		&& it.message.contains('policy:missing-cache'))
	assert app.protocols.runtime_plan_json.contains('"runtime_route_missing_transform"')
	assert app.protocols.runtime_plan_json.contains('"runtime_route_missing_policy"')
}

fn test_build_app_runtime_records_route_preflight_diagnostics() {
	plan := runtime_plan.RuntimePlan{
		listeners: {
			'web': runtime_plan.ListenerPlan{
				id:       'web'
				protocol: 'http'
			}
		}
		adapters:  {
			'ws': runtime_plan.AdapterPlan{
				id:   'ws'
				kind: 'websocket'
			}
		}
		pipelines: [
			runtime_plan.PipelinePlan{
				id:      'site/missing-adapter'
				ingress: runtime_plan.ResourceRef{
					domain: .listener
					id:     'web'
				}
				egress:  runtime_plan.ResourceRef{
					domain: .adapter
					id:     'missing'
				}
			},
			runtime_plan.PipelinePlan{
				id:      'site/resource-egress'
				ingress: runtime_plan.ResourceRef{
					domain: .listener
					id:     'web'
				}
				egress:  runtime_plan.ResourceRef{
					domain: .resource
					id:     'cache'
				}
			},
			runtime_plan.PipelinePlan{
				id:      'site/ws-adapter'
				ingress: runtime_plan.ResourceRef{
					domain: .listener
					id:     'web'
				}
				egress:  runtime_plan.ResourceRef{
					domain: .adapter
					id:     'ws'
				}
			},
		]
	}
	cfg := config.default_vhttpd_config()
	executor_plan := executor.LogicExecutorRuntimePlan.resolve_from_plan([]string{}, cfg, plan,
		'web') or { panic(err) }
	app := build_app_runtime(provider.ProviderRuntimeSettings{}, executor_plan, cfg, plan, server_lifecycle.AppRuntimeBuildConfig{
		plan_listener_id: 'web'
	})

	assert app.pipelines.http.rules.len == 0
	assert app.plan.diagnostics.any(it.code == 'runtime_route_missing_adapter'
		&& it.path == 'pipelines.site/missing-adapter.egress'
		&& it.message.contains('adapter:missing'))
	assert app.plan.diagnostics.any(it.code == 'runtime_route_unsupported_egress'
		&& it.path == 'pipelines.site/resource-egress.egress'
		&& it.message.contains('resource:cache'))
	assert app.plan.diagnostics.any(it.code == 'runtime_route_unsupported_adapter'
		&& it.path == 'adapters.ws' && it.message.contains('websocket'))
	assert app.protocols.runtime_plan_json.contains('"runtime_route_missing_adapter"')
	assert app.protocols.runtime_plan_json.contains('"runtime_route_unsupported_egress"')
	assert app.protocols.runtime_plan_json.contains('"runtime_route_unsupported_adapter"')
}

fn test_build_app_runtime_records_openai_protocol_diagnostics() {
	plan := runtime_plan.RuntimePlan{
		listeners: {
			'web': runtime_plan.ListenerPlan{
				id:       'web'
				protocol: 'http'
			}
		}
		adapters:  {
			'openai': runtime_plan.AdapterPlan{
				id:      'openai'
				kind:    'openai'
				options: runtime_plan.PlanOptions{
					strings:      {
						'default_backend': 'missing-default'
					}
					record_lists: {
						'backends': [
							{
								'base_url': 'https://api.example.test/v1'
							},
						]
						'routes':   [
							{
								'model':   'gpt-test'
								'backend': 'missing-route-backend'
							},
							{
								'id':      'chat'
								'model':   'gpt-chat'
								'backend': 'missing-route-backend'
							},
						]
					}
				}
			}
		}
		pipelines: [
			runtime_plan.PipelinePlan{
				id:      'site/openai'
				ingress: runtime_plan.ResourceRef{
					domain: .listener
					id:     'web'
				}
				egress:  runtime_plan.ResourceRef{
					domain: .adapter
					id:     'openai'
				}
			},
		]
	}
	cfg := config.default_vhttpd_config()
	executor_plan := executor.LogicExecutorRuntimePlan.resolve_from_plan([]string{}, cfg, plan,
		'web') or { panic(err) }
	app := build_app_runtime(provider.ProviderRuntimeSettings{}, executor_plan, cfg, plan, server_lifecycle.AppRuntimeBuildConfig{
		plan_listener_id: 'web'
	})

	assert app.plan.diagnostics.any(it.code == 'openai_backend_missing_id'
		&& it.path == 'adapters.openai.options.backends')
	assert app.plan.diagnostics.any(it.code == 'openai_default_backend_missing'
		&& it.path == 'adapters.openai.options.default_backend'
		&& it.message.contains('missing-default'))
	assert app.plan.diagnostics.any(it.code == 'openai_route_missing_id'
		&& it.path == 'adapters.openai.options.routes')
	assert app.plan.diagnostics.any(it.code == 'openai_route_backend_missing'
		&& it.path == 'adapters.openai.options.routes.chat.backend'
		&& it.message.contains('missing-route-backend'))
	assert app.protocols.runtime_plan_json.contains('"openai_backend_missing_id"')
	assert app.protocols.runtime_plan_json.contains('"openai_default_backend_missing"')
	assert app.protocols.runtime_plan_json.contains('"openai_route_missing_id"')
	assert app.protocols.runtime_plan_json.contains('"openai_route_backend_missing"')
}

fn test_build_app_runtime_loads_openai_protocol_records_from_v2_toml() {
	temp_dir := os.join_path(os.temp_dir(), 'vhttpd_app_runtime_openai_records_test')
	os.mkdir_all(temp_dir) or { panic(err) }
	config_file := os.join_path(temp_dir, 'vhttpd.toml')
	os.write_file(config_file, '
version = 2

[listeners.web]
protocol = "http"
transport = "tcp"
host = "127.0.0.1"
port = 18082

[adapters.openai]
kind = "openai"
options = { default_backend = "main", base_path = "/ai" }
list_options = { chat = ["gpt-a", "gpt-b"] }
record_options = { backends = [{ id = "main", kind = "openai_http", base_url = "https://api.example.test/v1", api_key_env = "TEST_OPENAI_KEY" }], routes = [{ id = "chat", model = "gpt-a", backend = "main", upstream_model = "gpt-upstream" }] }

[[pipelines]]
id = "site/openai"
ingress = "listener:web"
match.paths = ["/ai/*"]
egress = "adapter:openai"
') or {
		panic(err)
	}
	defer {
		os.rmdir_all(temp_dir) or {}
	}
	plan := config.load_runtime_plan_file(config_file) or { panic(err) }
	cfg := config.default_vhttpd_config()
	executor_plan := executor.LogicExecutorRuntimePlan.resolve_from_plan([]string{}, cfg, plan,
		'web') or { panic(err) }
	app := build_app_runtime(provider.ProviderRuntimeSettings{}, executor_plan, cfg, plan, server_lifecycle.AppRuntimeBuildConfig{
		plan_listener_id: 'web'
		workdir:          temp_dir
	})

	assert app.protocols.openai.enabled
	assert app.protocols.openai.base_path == '/ai'
	assert app.protocols.openai.default_backend == 'main'
	assert app.protocols.openai.backends['main'].kind == 'openai_http'
	assert app.protocols.openai.backends['main'].base_url == 'https://api.example.test/v1'
	assert app.protocols.openai.backends['main'].api_key_env == 'TEST_OPENAI_KEY'
	assert app.protocols.openai.routes['chat'].model == 'gpt-a'
	assert app.protocols.openai.routes['chat'].models == ['gpt-a', 'gpt-b']
	assert app.protocols.openai.routes['chat'].backend == 'main'
	assert app.protocols.openai.routes['chat'].upstream_model == 'gpt-upstream'
	assert app.plan.diagnostics.len == 0
}

fn test_build_app_runtime_records_mcp_protocol_diagnostics() {
	plan := runtime_plan.RuntimePlan{
		listeners: {
			'web': runtime_plan.ListenerPlan{
				id:       'web'
				protocol: 'http'
			}
		}
		adapters:  {
			'mcp': runtime_plan.AdapterPlan{
				id:      'mcp'
				kind:    'mcp'
				options: runtime_plan.PlanOptions{
					strings: {
						'sampling_capability_policy': 'surprise'
					}
				}
			}
		}
		pipelines: [
			runtime_plan.PipelinePlan{
				id:      'site/mcp'
				ingress: runtime_plan.ResourceRef{
					domain: .listener
					id:     'web'
				}
				egress:  runtime_plan.ResourceRef{
					domain: .adapter
					id:     'mcp'
				}
			},
		]
	}
	cfg := config.default_vhttpd_config()
	executor_plan := executor.LogicExecutorRuntimePlan.resolve_from_plan([]string{}, cfg, plan,
		'web') or { panic(err) }
	app := build_app_runtime(provider.ProviderRuntimeSettings{}, executor_plan, cfg, plan, server_lifecycle.AppRuntimeBuildConfig{
		plan_listener_id: 'web'
	})

	assert app.protocols.mcp.sampling_capability_policy == 'warn'
	assert app.plan.diagnostics.any(it.code == 'mcp_sampling_capability_policy_invalid'
		&& it.path == 'adapters.mcp.options.sampling_capability_policy'
		&& it.message.contains('surprise'))
	assert app.protocols.runtime_plan_json.contains('"mcp_sampling_capability_policy_invalid"')
}

fn test_named_fallback_engine_has_one_owner_in_both_route_orders() ! {
	root := os.real_path(os.join_path(os.dir(@FILE), '..'))
	dir := os.join_path(os.temp_dir(), 'vh-alias-${os.getpid()}')
	os.mkdir_all(dir)!
	defer { os.rmdir_all(dir) or {} }
	path := os.join_path(dir, 'vhttpd.toml')
	for first in ['sql', 'js'] {
		second := if first == 'sql' { 'js' } else { 'sql' }
		os.write_file(path, '
version=2
[listeners.web]
protocol="http"
host="127.0.0.1"
port=19991
[engines.sql]
kind="php-worker"
entry="${root}/php/package/bin/vphp-worker"
app="${root}/examples/mcp-app.php"
socket="${dir}/test.sock"
autostart=true
[engines.js]
kind="vjsx"
entry="${root}/examples/vjsx/api-demo-handler.mts"
[engines.vjsx]
kind="vjsx"
entry="${root}/examples/vjsx/api-demo-handler.mts"
[adapters.vjsx]
kind="http-handler"
engine="engine:vjsx"
[adapters.sql]
kind="http-handler"
engine="engine:sql"
[adapters.js]
kind="http-handler"
engine="engine:js"
[[pipelines]]
id="${first}"
ingress="listener:web"
match.paths=["/${first}"]
egress="adapter:${first}"
[[pipelines]]
id="${second}"
ingress="listener:web"
match.paths=["/${second}"]
egress="adapter:${second}"
[[pipelines]]
id="other"
ingress="listener:web"
match.paths=["/other"]
egress="adapter:vjsx"
')!
		plan := config.load_runtime_plan_file(path)!
		cfg := config.default_vhttpd_config()
		selection := executor.LogicExecutorRuntimePlan.resolve_from_plan([], cfg, plan, 'web')!
		mut runtime := build_engine_runtime_with_diagnostics_from_plan(cfg, selection, plan,
			'web', runtime_routes_from_plan(plan, 'web'), server_lifecycle.AppRuntimeBuildConfig{}).runtime
		assert runtime.primary_engine_id == first
		assert runtime.additional.len == 2
		assert second in runtime.additional
		assert 'vjsx' in runtime.additional
		assert !runtime.lookup_engine('vjsx', .dispatch_pool)?.is_primary
		assert runtime.lookup_engine(first, .dispatch_pool)?.is_primary
		assert !runtime.lookup_engine(second, .dispatch_pool)?.is_primary
		runtime.primary.logic_executor.close()
		for _, mut state in runtime.additional { state.logic_executor.close() }
	}
}
