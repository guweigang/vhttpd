module config

import os
import runtime_plan
import toml

const legacy_config_version = 1
const v2_config_version = 2

pub fn detect_config_version(text string) !int {
	doc := toml.parse_text(text)!
	if version_any := doc.value_opt('version') {
		return version_any.int()
	}
	return legacy_config_version
}

pub fn load_runtime_plan(args []string) !runtime_plan.RuntimePlan {
	config_path := config_path_from_args(args)
	if config_path == '' {
		return compile_v1_runtime_plan(default_vhttpd_config())
	}
	return load_runtime_plan_file(config_path)
}

pub fn load_runtime_plan_or_compile_config(args []string, cfg VhttpdConfig) !runtime_plan.RuntimePlan {
	config_path := config_path_from_args(args)
	if config_path == '' {
		return compile_v1_runtime_plan(cfg)
	}
	return load_runtime_plan_file(config_path)
}

pub fn load_runtime_plan_file(config_path string) !runtime_plan.RuntimePlan {
	text := os.read_file(config_path)!
	version := detect_config_version(text)!
	if version == v2_config_version {
		mut cfg := load_v2_config_file_with_includes(config_path)!
		return compile_v2_runtime_plan(cfg, os.abs_path(config_path), false)
	}
	if version == legacy_config_version {
		cfg := load_vhttpd_config(['--config', config_path])!
		return compile_v1_runtime_plan(cfg)
	}
	return error('runtime_plan_unsupported_version:${version}')
}

pub fn load_runtime_plan_text(text string, source_path string) !runtime_plan.RuntimePlan {
	version := detect_config_version(text)!
	if version == v2_config_version {
		mut cfg := decode_v2_config_text_with_includes(text, source_path)!
		abs_source := if source_path.trim_space() == '' { '' } else { os.abs_path(source_path) }
		return compile_v2_runtime_plan(cfg, abs_source, false)
	}
	if version == legacy_config_version {
		return error('runtime_plan_text_legacy_config_unsupported')
	}
	return error('runtime_plan_unsupported_version:${version}')
}

fn load_v2_config_file_with_includes(config_path string) !V2Config {
	mut seen := map[string]bool{}
	mut sources := []RuntimeConfigSource{}
	return load_v2_config_file_with_overrides(config_path, '', map[string]string{}, mut seen, mut sources)
}

// RuntimeConfigSource describes declarations in a physical config file before include merging.
// It contains identifiers only; credentials and resolved secret values are never returned.
pub struct RuntimeConfigSource {
pub:
	path                string
	parent_path         string
	relay_ids           []string
	pipeline_ids        []string
	websocket_listeners []string
	adapter_ids         []string
	engine_ids          []string
}

pub fn runtime_config_sources(config_path string) ![]RuntimeConfigSource {
	text := os.read_file(config_path)!
	if detect_config_version(text)! != v2_config_version {
		return [RuntimeConfigSource{ path: os.abs_path(config_path) }]
	}
	mut seen := map[string]bool{}
	mut sources := []RuntimeConfigSource{}
	load_v2_config_file_with_overrides(config_path, '', map[string]string{}, mut seen, mut sources)!
	return sources
}

// Compile the entire project with unsaved file contents, preserving each include's
// original base directory and the normal variable, cycle and duplicate checks.
pub fn load_runtime_plan_with_overrides(config_path string, overrides map[string]string) !runtime_plan.RuntimePlan {
	root := os.abs_path(config_path)
	text := overrides[root] or { os.read_file(root)! }
	if detect_config_version(text)! != v2_config_version {
		return error('runtime_plan_text_legacy_config_unsupported')
	}
	mut seen := map[string]bool{}
	mut sources := []RuntimeConfigSource{}
	mut cfg := load_v2_config_file_with_overrides(root, '', overrides, mut seen, mut sources)!
	for path, _ in overrides {
		if !sources.any(it.path == path) {
			return error('runtime_plan_override_not_in_project:${path}')
		}
	}
	return compile_v2_runtime_plan(cfg, root, false)
}

fn load_v2_config_file_with_seen(config_path string, mut seen map[string]bool) !V2Config {
	mut sources := []RuntimeConfigSource{}
	return load_v2_config_file_with_overrides(config_path, '', map[string]string{}, mut seen, mut sources)
}

fn load_v2_config_file_with_overrides(config_path string, parent_path string, overrides map[string]string, mut seen map[string]bool, mut sources []RuntimeConfigSource) !V2Config {
	abs_path := os.abs_path(config_path)
	if seen[abs_path] {
		return error('v2_config_include_cycle:${abs_path}')
	}
	seen[abs_path] = true
	text := overrides[abs_path] or { os.read_file(abs_path)! }
	mut cfg := decode_v2_config_strict(text)!
	include_paths := cfg.include.clone()
	cfg.include = []string{}
	resolve_v2_config_variables_and_paths(mut cfg, abs_path)!
	mut relay_ids := cfg.relays.keys()
	relay_ids.sort()
	mut engine_ids := cfg.engines.keys()
	engine_ids.sort()
	mut adapter_ids := cfg.adapters.keys()
	adapter_ids.sort()
	mut websocket_listeners := []string{}
	for id, listener in cfg.listeners {
		if listener.protocol == 'websocket' { websocket_listeners << id }
	}
	websocket_listeners.sort()
	sources << RuntimeConfigSource{
		path:                abs_path
		parent_path:         parent_path
		relay_ids:           relay_ids
		pipeline_ids:        cfg.pipelines.map(it.id)
		websocket_listeners: websocket_listeners
		adapter_ids:         adapter_ids
		engine_ids: engine_ids
	}
	for include_path in include_paths {
		resolved := resolve_config_path(resolve_config_base_dir(abs_path), include_path)
		child := load_v2_config_file_with_overrides(resolved, abs_path, overrides, mut seen, mut sources)!
		merge_v2_config_include(mut cfg, child, resolved)!
	}
	seen.delete(abs_path)
	return cfg
}

fn decode_v2_config_text_with_includes(text string, source_path string) !V2Config {
	mut cfg := decode_v2_config_strict(text)!
	include_paths := cfg.include.clone()
	cfg.include = []string{}
	resolve_v2_config_variables_and_paths(mut cfg, source_path)!
	if include_paths.len == 0 {
		return cfg
	}
	if source_path.trim_space() == '' {
		return error('v2_config_include_requires_source_path')
	}
	mut seen := {
		os.abs_path(source_path): true
	}
	for include_path in include_paths {
		resolved := resolve_config_path(resolve_config_base_dir(source_path), include_path)
		child := load_v2_config_file_with_seen(resolved, mut seen)!
		merge_v2_config_include(mut cfg, child, resolved)!
	}
	return cfg
}

fn decode_v2_config_strict(text string) !V2Config {
	doc := toml.parse_text(text)!
	root := doc.to_any().as_map()
	validate_v2_config_keys(doc, root)!
	mut cfg := doc.decode[V2Config]()!
	for id, entry in (root['relays'] or { toml.Any(map[string]toml.Any{}) }).as_map() {
		cfg.relay_fields[id] = entry.as_map().keys()
	}
	apply_v2_provider_specs(text, doc, mut cfg)
	apply_v2_extension_options(root, mut cfg)
	apply_v2_pipeline_match_queries(root, mut cfg)
	return cfg
}

fn merge_v2_config_include(mut target V2Config, source V2Config, source_path string) ! {
	if source.network != V2NetworkSpec{} {
		if target.network != V2NetworkSpec{} { return error('duplicate network configuration') }
		target.network = source.network
	}
	merge_v2_named_map[V2ListenerSpec](mut target.listeners, source.listeners, 'listeners',
		source_path)!
	merge_v2_resources(mut target.resources, source.resources, source_path)!
	merge_v2_named_map[V2EngineSpec](mut target.engines, source.engines, 'engines', source_path)!
	merge_v2_named_map[V2AdapterSpec](mut target.adapters, source.adapters, 'adapters', source_path)!
	merge_v2_named_map[V2TransformSpec](mut target.transforms, source.transforms, 'transforms',
		source_path)!
	merge_v2_policies_include(mut target.policies, source.policies, source_path)!
	merge_v2_named_map[V2ProviderSpec](mut target.providers, source.providers, 'providers',
		source_path)!
	// Relay fragments may contribute disjoint fields. A repeated field is an
	// error, even if equal: include ordering never silently overrides a value.
	for id, value in source.relays {
		if id !in target.relays {
			target.relays[id] = value
			target.relay_fields[id] = source.relay_fields[id].clone()
			continue
		}
		mut previous := target.relays[id]
		for key in source.relay_fields[id] {
			if key in target.relay_fields[id] { return error('v2_config_include_duplicate:relays.${id}.${key}:${source_path}') }
		}
		$for field in V2RelaySpec.fields {
			if field.name in source.relay_fields[id] { previous.$(field.name) = value.$(field.name) }
		}
		target.relays[id] = previous
		mut fields := target.relay_fields[id].clone()
		fields << source.relay_fields[id]
		target.relay_fields[id] = fields
	}
	merge_v2_pipelines(mut target.pipelines, source.pipelines, source_path)!
}

fn merge_v2_named_map[T](mut target map[string]T, source map[string]T, domain string, source_path string) ! {
	for id, value in source {
		if id in target {
			return error('v2_config_include_duplicate:${domain}.${id}:${source_path}')
		}
		target[id] = value
	}
}

fn merge_v2_resources(mut target V2ResourceSpecs, source V2ResourceSpecs, source_path string) ! {
	merge_v2_named_map[V2DbResourceSpec](mut target.db, source.db, 'resources.db', source_path)!
	merge_v2_named_map[V2CacheResourceSpec](mut target.cache, source.cache, 'resources.cache',
		source_path)!
	merge_v2_named_map[V2StorageResourceSpec](mut target.storage, source.storage,
		'resources.storage', source_path)!
	merge_v2_named_map[V2SecretResourceSpec](mut target.secret, source.secret, 'resources.secret',
		source_path)!
}

fn merge_v2_policies_include(mut target V2PolicySpecs, source V2PolicySpecs, source_path string) ! {
	merge_v2_named_map[V2CachePolicySpec](mut target.cache, source.cache, 'policies.cache',
		source_path)!
	merge_v2_named_map[V2LimitPolicySpec](mut target.limits, source.limits, 'policies.limits',
		source_path)!
	merge_v2_named_map[V2SecurityPolicySpec](mut target.security, source.security,
		'policies.security', source_path)!
	merge_v2_named_map[V2ResponsePolicySpec](mut target.response, source.response,
		'policies.response', source_path)!
	merge_v2_named_map[V2RetryPolicySpec](mut target.retry, source.retry, 'policies.retry',
		source_path)!
	merge_v2_named_map[V2ConcurrencyPolicySpec](mut target.concurrency, source.concurrency,
		'policies.concurrency', source_path)!
}

fn merge_v2_pipelines(mut target []V2PipelineSpec, source []V2PipelineSpec, source_path string) ! {
	mut seen := map[string]bool{}
	for pipeline in target {
		if pipeline.id.trim_space() != '' {
			seen[pipeline.id] = true
		}
	}
	for pipeline in source {
		if pipeline.id.trim_space() != '' && seen[pipeline.id] {
			return error('v2_config_include_duplicate:pipelines.${pipeline.id}:${source_path}')
		}
		if pipeline.id.trim_space() != '' {
			seen[pipeline.id] = true
		}
		target << pipeline
	}
}

fn apply_v2_provider_specs(text string, doc toml.Doc, mut cfg V2Config) {
	providers := v2_provider_specs_from_text(text, doc, cfg.providers)
	if providers.len > 0 {
		cfg.providers = providers.clone()
	}
}

fn v2_provider_specs_from_text(text string, doc toml.Doc, existing map[string]V2ProviderSpec) map[string]V2ProviderSpec {
	mut provider_ids := provider_ids_from_v2_text(text)
	if providers_any := doc.value_opt('providers') {
		providers_root := providers_any.as_map()
		for id in providers_root.keys() {
			provider_ids[id] = true
		}
	}
	if provider_ids.len > 0 {
		mut providers := map[string]V2ProviderSpec{}
		for id, provider in existing {
			providers[id] = provider
		}
		mut ids := provider_ids.keys()
		ids.sort()
		for id in ids {
			mut provider := providers[id] or { V2ProviderSpec{} }
			if runtime_any := doc.value_opt('providers.${id}.runtime') {
				runtime_root := runtime_any.as_map()
				mut runtime := provider.runtime
				if driver_any := runtime_root['driver'] {
					runtime.driver = driver_any.string()
				}
				if protocol_any := runtime_root['protocol'] {
					runtime.protocol = protocol_any.string()
				}
				if plugin_any := runtime_root['plugin'] {
					runtime.plugin = plugin_any.string()
				}
				if engine_any := runtime_root['engine'] {
					runtime.engine = engine_any.string()
				}
				provider.runtime = runtime
			}
			if hooks_any := doc.value_opt('providers.${id}.hooks') {
				provider.hooks = decode_v2_string_options(hooks_any)
			}
			if capabilities_any := doc.value_opt('providers.${id}.capabilities') {
				provider.capabilities = decode_v2_string_options(capabilities_any)
			}
			if runtime_driver_any := doc.value_opt('providers.${id}.runtime_driver') {
				provider.runtime_driver = runtime_driver_any.string()
			}
			if runtime_plugin_any := doc.value_opt('providers.${id}.runtime_plugin') {
				provider.runtime_plugin = runtime_plugin_any.string()
			}
			if options_any := doc.value_opt('providers.${id}.options') {
				provider.options = decode_v2_string_options(options_any)
			}
			providers[id] = provider
		}
		return providers
	}
	return existing.clone()
}

fn provider_ids_from_v2_text(text string) map[string]bool {
	mut ids := map[string]bool{}
	for raw_line in text.split_into_lines() {
		line := raw_line.trim_space()
		if !line.starts_with('[providers.') {
			continue
		}
		table := line.trim_left('[').trim_right(']')
		parts := table.split('.')
		if parts.len >= 2 && parts[0] == 'providers' && parts[1].trim_space() != '' {
			ids[parts[1].trim_space()] = true
		}
	}
	return ids
}

fn apply_v2_extension_options(root map[string]toml.Any, mut cfg V2Config) {
	if adapters_any := root['adapters'] {
		adapters_root := adapters_any.as_map()
		for id, spec_any in adapters_root {
			spec_root := spec_any.as_map()
			mut adapter := cfg.adapters[id] or { continue }
			if int_options_any := spec_root['int_options'] {
				adapter.int_options = decode_v2_int_options(int_options_any)
			}
			if bool_options_any := spec_root['bool_options'] {
				adapter.bool_options = decode_v2_bool_options(bool_options_any)
			}
			if list_options_any := spec_root['list_options'] {
				adapter.list_options = decode_v2_list_options(list_options_any)
			}
			if map_options_any := spec_root['map_options'] {
				adapter.map_options = decode_v2_map_options(map_options_any)
			}
			if record_options_any := spec_root['record_options'] {
				adapter.record_options = decode_v2_record_options(record_options_any)
			}
			cfg.adapters[id] = adapter
		}
	}
	if transforms_any := root['transforms'] {
		transforms_root := transforms_any.as_map()
		for id, spec_any in transforms_root {
			spec_root := spec_any.as_map()
			mut transform := cfg.transforms[id] or { continue }
			if int_options_any := spec_root['int_options'] {
				transform.int_options = decode_v2_int_options(int_options_any)
			}
			if bool_options_any := spec_root['bool_options'] {
				transform.bool_options = decode_v2_bool_options(bool_options_any)
			}
			if list_options_any := spec_root['list_options'] {
				transform.list_options = decode_v2_list_options(list_options_any)
			}
			if map_options_any := spec_root['map_options'] {
				transform.map_options = decode_v2_map_options(map_options_any)
			}
			if record_options_any := spec_root['record_options'] {
				transform.record_options = decode_v2_record_options(record_options_any)
			}
			cfg.transforms[id] = transform
		}
	}
}

fn apply_v2_pipeline_match_queries(root map[string]toml.Any, mut cfg V2Config) {
	pipelines_any := root['pipelines'] or { return }
	if pipelines_any is []toml.Any {
		for index, pipeline_any in pipelines_any {
			if index >= cfg.pipelines.len {
				continue
			}
			if pipeline_any is map[string]toml.Any {
				match_any := pipeline_any['match'] or { continue }
				if match_any is map[string]toml.Any {
					query_any := match_any['query'] or { continue }
					mut pipeline := cfg.pipelines[index]
					pipeline.match.query = decode_v2_query_options(query_any)
					cfg.pipelines[index] = pipeline
				}
			}
		}
	}
}

fn decode_v2_string_options(options_any toml.Any) map[string]string {
	mut options := map[string]string{}
	for key, value in options_any.as_map() {
		options[key] = value.string()
	}
	return options
}

fn decode_v2_query_options(options_any toml.Any) map[string][]string {
	mut options := map[string][]string{}
	for key, value_any in options_any.as_map() {
		if value_any is []toml.Any {
			mut values := []string{}
			for item in value_any {
				value := item.string().trim_space()
				if value != '' {
					values << value
				}
			}
			options[key] = values.clone()
			continue
		}
		value := value_any.string().trim_space()
		if value != '' {
			options[key] = [value]
		}
	}
	return options
}

fn decode_v2_int_options(options_any toml.Any) map[string]int {
	mut options := map[string]int{}
	for key, value in options_any.as_map() {
		options[key] = value.int()
	}
	return options
}

fn decode_v2_bool_options(options_any toml.Any) map[string]bool {
	mut options := map[string]bool{}
	for key, value in options_any.as_map() {
		options[key] = value.bool()
	}
	return options
}

fn decode_v2_list_options(options_any toml.Any) map[string][]string {
	mut options := map[string][]string{}
	for key, values_any in options_any.as_map() {
		options[key] = values_any.array().map(it.string())
	}
	return options
}

fn decode_v2_map_options(options_any toml.Any) map[string]map[string]string {
	mut options := map[string]map[string]string{}
	for key, values_any in options_any.as_map() {
		mut values := map[string]string{}
		for item_key, item_value in values_any.as_map() {
			values[item_key] = item_value.string()
		}
		options[key] = values.clone()
	}
	return options
}

fn decode_v2_record_options(record_options_any toml.Any) map[string][]map[string]string {
	mut record_options := map[string][]map[string]string{}
	for name, records_any in record_options_any.as_map() {
		mut records := []map[string]string{}
		for record_any in records_any.array() {
			mut record := map[string]string{}
			for key, value in record_any.as_map() {
				record[key] = value.string()
			}
			records << record
		}
		record_options[name] = records
	}
	return record_options
}

fn resolve_v2_config_variables_and_paths(mut cfg V2Config, config_path string) ! {
	env_map := os.environ()
	base_dir := resolve_config_base_dir(config_path)
	vars := {
		'config.dir': base_dir
		'paths.root': base_dir
	}
	cfg.server.pid_file = resolve_v2_path_string(cfg.server.pid_file, base_dir, 'server', vars,
		env_map)!
	cfg.observability.event_log = resolve_v2_path_string(cfg.observability.event_log, base_dir,
		'observability', vars, env_map)!
	for id, mut listener in cfg.listeners {
		listener.tls.cert = resolve_v2_path_string(listener.tls.cert, base_dir,
			'listeners.${id}.tls', vars, env_map)!
		listener.tls.cert_key = resolve_v2_path_string(listener.tls.cert_key, base_dir,
			'listeners.${id}.tls', vars, env_map)!
		for i, mut certificate in listener.tls.certificates {
			certificate.cert = resolve_v2_path_string(certificate.cert, base_dir,
				'listeners.${id}.tls.certificates', vars, env_map)!
			certificate.cert_key = resolve_v2_path_string(certificate.cert_key, base_dir,
				'listeners.${id}.tls.certificates', vars, env_map)!
			listener.tls.certificates[i] = certificate
		}
		cfg.listeners[id] = listener
	}
	for id, mut resource in cfg.resources.cache {
		resource.socket = resolve_v2_path_string(resource.socket, base_dir,
			'resources.cache.${id}', vars, env_map)!
		cfg.resources.cache[id] = resource
	}
	for id, mut resource in cfg.resources.storage {
		resource.root = resolve_v2_path_string(resource.root, base_dir, 'resources.storage.${id}',
			vars, env_map)!
		cfg.resources.storage[id] = resource
	}
	for id, mut engine in cfg.engines {
		if engine.entry != 'builtin:acme' {
			engine.entry = resolve_v2_path_string(engine.entry, base_dir, 'engines.${id}', vars,
				env_map)!
		}
		engine.app = resolve_v2_path_string(engine.app, base_dir, 'engines.${id}', vars, env_map)!
		engine.module_root = resolve_v2_path_string(engine.module_root, base_dir, 'engines.${id}',
			vars, env_map)!
		engine.build_root = resolve_v2_path_string(engine.build_root, base_dir, 'engines.${id}',
			vars, env_map)!
		engine.socket = resolve_v2_path_string(engine.socket, base_dir, 'engines.${id}', vars,
			env_map)!
		engine.socket_prefix = resolve_v2_path_string(engine.socket_prefix, base_dir,
			'engines.${id}', vars, env_map)!
		engine.signature_root = resolve_v2_path_string(engine.signature_root, base_dir,
			'engines.${id}', vars, env_map)!
		for i, raw in engine.sockets {
			engine.sockets[i] = resolve_v2_path_string(raw, base_dir, 'engines.${id}', vars,
				env_map)!
		}
		for i, raw in engine.extensions {
			engine.extensions[i] = resolve_v2_path_string(raw, base_dir, 'engines.${id}', vars,
				env_map)!
		}
		for key, raw in engine.env {
			engine.env[key] = resolve_v2_value_string(raw, 'engines.${id}.env', vars, env_map)!
		}
		for key, raw in engine.options {
			engine.options[key] = resolve_v2_value_string(raw, 'engines.${id}.options', vars,
				env_map)!
		}
		cfg.engines[id] = engine
	}
	for id, mut relay in cfg.relays {
		if token := relay.options['token'] {
			if token.starts_with('\${env.') && token.ends_with('}') {
				relay.options['token'] = resolve_v2_value_string(token, 'relays.${id}', vars, env_map)!
				cfg.relays[id] = relay
			}
		} else if relay.token.starts_with('\${env.') && relay.token.ends_with('}') {
			relay.token = resolve_v2_value_string(relay.token, 'relays.${id}', vars, env_map)!
			cfg.relays[id] = relay
		}
	}

	for id, mut adapter in cfg.adapters {
		adapter.document_root = resolve_v2_path_string(adapter.document_root, base_dir,
			'adapters.${id}', vars, env_map)!
		adapter.root = resolve_v2_path_string(adapter.root, base_dir, 'adapters.${id}', vars,
			env_map)!
		for key, raw in adapter.options {
			adapter.options[key] = resolve_v2_value_string(raw, 'adapters.${id}.options', vars,
				env_map)!
		}
		cfg.adapters[id] = adapter
	}
}

fn resolve_v2_value_string(raw string, scope string, vars map[string]string, env_map map[string]string) !string {
	value, _ := expand_config_string(raw, scope, vars, env_map, false)!
	return value
}

fn resolve_v2_path_string(raw string, root string, scope string, vars map[string]string, env_map map[string]string) !string {
	value := resolve_v2_value_string(raw, scope, vars, env_map)!
	return resolve_config_path(root, value)
}

fn validate_v2_config_keys(doc toml.Doc, root map[string]toml.Any) ! {
	validate_keys(root, '', ['version', 'network', 'include', 'server', 'listeners', 'control',
		'observability', 'resources', 'engines', 'adapters', 'transforms', 'policies', 'providers',
		'pipelines', 'relays'])!
	validate_optional_table(root, 'server', ['timezone', 'pid_file', 'shutdown_timeout_ms'])!
	validate_optional_table(root, 'network', ['geoip'])!
	if network := root['network'] {
		validate_optional_table(network.as_map(), 'geoip', ['database', 'sha256'])!
	}
	validate_listener_specs(root)!
	validate_optional_table(root, 'control', ['listener', 'token', 'internal_socket'])!
	validate_observability_specs(root)!
	validate_resource_specs(root)!
	validate_named_specs(root, 'engines', ['kind', 'entry', 'app', 'binary', 'module_root',
		'build_root', 'runtime_profile', 'pool_size', 'thread_count', 'queue_capacity',
		'execution_timeout_ms', 'promise_timeout_ms', 'memory_limit_mb',
		'queue_timeout_ms', 'read_timeout_ms', 'restart_backoff_ms', 'restart_backoff_max_ms',
		'max_requests', 'autostart', 'stream_dispatch', 'websocket_dispatch', 'enable_fs',
		'enable_process', 'enable_network', 'socket', 'socket_prefix', 'sockets', 'signature_root',
		'signature_include', 'signature_exclude', 'resources', 'capabilities', 'env', 'args',
		'extensions', 'upstream', 'upgrade', 'preserve_host', 'options'])!
	validate_named_specs(root, 'adapters', ['kind', 'engine', 'storage', 'document_root', 'index',
		'root', 'base_url', 'timeout_ms', 'max_body_bytes', 'completed_pipeline', 'topic', 'provider',
		'action', 'capability', 'runtime_driver', 'runtime_plugin', 'runtime_engine', 'options',
		'int_options', 'bool_options', 'list_options', 'map_options', 'record_options'])!
	validate_named_specs(root, 'transforms', ['kind', 'engine', 'handler', 'target', 'strip_prefix',
		'options', 'int_options', 'bool_options', 'list_options', 'map_options', 'record_options'])!
	validate_policy_specs(root)!
	validate_provider_specs(doc)!
	validate_pipeline_specs(root)!
	validate_named_specs(root, 'relays', ['mode', 'carrier', 'listener', 'auth', 'url', 'path',
		'node_id', 'token', 'autostart', 'multi_session', 'auth_adapter', 'auth_route',
		'max_channels', 'channel_buffer', 'reconnect_delay_ms', 'options'])!
}

fn validate_provider_specs(doc toml.Doc) ! {
	value := doc.value_opt('providers') or { return }
	if value is map[string]toml.Any {
		for id, spec_any in value {
			if spec_any is map[string]toml.Any {
				validate_keys(spec_any, 'providers.${id}', ['runtime', 'hooks', 'capabilities',
					'runtime_driver', 'runtime_plugin', 'options'])!
				runtime_any := spec_any['runtime'] or { continue }
				if runtime_any is map[string]toml.Any {
					validate_keys(runtime_any, 'providers.${id}.runtime', ['driver', 'protocol',
						'plugin', 'engine'])!
				}
			}
		}
	}
}

fn validate_keys(entry map[string]toml.Any, path string, allowed []string) ! {
	for key, _ in entry {
		if key !in allowed {
			return error('v2_config_unknown_field:${format_config_path(path, key)}')
		}
	}
}

fn format_config_path(path string, key string) string {
	if path == '' {
		return key
	}
	return '${path}.${key}'
}

fn validate_optional_table(root map[string]toml.Any, key string, allowed []string) ! {
	value := root[key] or { return }
	if value is map[string]toml.Any {
		validate_keys(value, key, allowed)!
	}
}

fn validate_named_specs(root map[string]toml.Any, key string, allowed []string) ! {
	value := root[key] or { return }
	if value is map[string]toml.Any {
		for id, spec_any in value {
			if spec_any is map[string]toml.Any {
				validate_keys(spec_any, '${key}.${id}', allowed)!
			}
		}
	}
}

fn validate_listener_specs(root map[string]toml.Any) ! {
	value := root['listeners'] or { return }
	if value is map[string]toml.Any {
		for id, spec_any in value {
			if spec_any is map[string]toml.Any {
				validate_keys(spec_any, 'listeners.${id}', ['protocol', 'transport', 'host', 'port',
					'tls', 'http_workers', 'client_address'])!
				if client := spec_any['client_address'] {
					if client !is map[string]toml.Any { return error('invalid client_address') }
					validate_keys(client, 'client_address', ['mode', 'trusted_proxies', 'max_hops',
						'max_header_bytes'])!
					for k in ['max_hops', 'max_header_bytes'] {
						if n := client[k] {
							if n !is i64 || n.i64() < 1 || n.i64() > 16384 {
								return error('invalid client_address limit')
							}
						}
					}
					if mode := client['mode'] {
						if mode !is string || mode.string() !in ['peer', 'xff'] {
							return error('invalid client_address mode')
						}
					}
					validate_network_lists(client, ['trusted_proxies'])!
				}
				if workers := spec_any['http_workers'] {
					if workers !is i64 || workers.i64() < 0 || workers.i64() > 32 {
						return error('invalid_http_workers:' + id)
					}
				}
				if transport := spec_any['transport'] {
					if transport.string() == 'internal' && ('host' in spec_any || 'port' in spec_any
						|| 'tls' in spec_any) {
						return error('invalid_internal_listener:' + id)
					}
				}
				tls_any := spec_any['tls'] or { continue }
				if tls_any is map[string]toml.Any {
					validate_keys(tls_any, 'listeners.${id}.tls', ['enabled', 'cert', 'cert_key',
						'activation', 'managed_by', 'certificates'])!
					validate_array_specs(tls_any, 'certificates',
						'listeners.${id}.tls.certificates', ['hosts', 'cert', 'cert_key'])!
				}
			}
		}
	}
}

fn validate_observability_specs(root map[string]toml.Any) ! {
	value := root['observability'] or { return }
	if value is map[string]toml.Any {
		validate_keys(value, 'observability', ['event_log', 'log_level', 'tracing'])!
		tracing_any := value['tracing'] or { return }
		if tracing_any is map[string]toml.Any {
			validate_keys(tracing_any, 'observability.tracing', ['enabled', 'exporter', 'endpoint',
				'sample_rate'])!
		}
	}
}

fn validate_resource_specs(root map[string]toml.Any) ! {
	value := root['resources'] or { return }
	if value is map[string]toml.Any {
		validate_keys(value, 'resources', ['db', 'cache', 'storage', 'secret'])!
		validate_named_specs(value, 'db', ['kind', 'host', 'port', 'database', 'username', 'password',
			'pool_size', 'idle_ping_ms', 'init_sql', 'options'])!
		validate_named_specs(value, 'cache', ['kind', 'socket', 'url', 'namespace', 'options'])!
		validate_named_specs(value, 'storage', ['kind', 'root', 'bucket', 'options'])!
		validate_named_specs(value, 'secret', ['kind', 'source', 'options'])!
	}
}

fn validate_policy_specs(root map[string]toml.Any) ! {
	value := root['policies'] or { return }
	if value is map[string]toml.Any {
		validate_keys(value, 'policies', ['cache', 'limits', 'security', 'response', 'retry',
			'concurrency'])!
		validate_named_specs(value, 'cache', ['cache_control', 'ttl_ms', 'bypass_cookie_patterns',
			'ignore_cookie_patterns', 'vary'])!
		if policies := value['cache'] {
			for id, policy in policies.as_map() {
				items := policy.as_map()['vary'] or { continue }
				if items !is []toml.Any { return error('invalid cache vary list: ' + id) }
				for item in items.array() {
					if item !is string { return error('invalid cache vary field: ' + id) }
				}
			}
		}
		validate_named_specs(value, 'limits', ['max_body_bytes', 'timeout_ms', 'queue_capacity'])!
		validate_named_specs(value, 'security', ['required_headers', 'denied_query_patterns',
			'allowed_origins'])!
		validate_named_specs(value, 'response', ['headers'])!
		validate_named_specs(value, 'retry', ['max_attempts', 'backoff_ms', 'backoff_max_ms'])!
		validate_named_specs(value, 'concurrency', ['max_in_flight', 'queue_capacity',
			'queue_timeout_ms', 'max_queue_per_key', 'affinity_enabled', 'actor_enabled',
			'actor_fallback', 'affinity_source', 'affinity_key', 'affinity_scope',
			'affinity_fallback', 'events', 'options', 'record_options'])!
	}
}

fn validate_pipeline_specs(root map[string]toml.Any) ! {
	value := root['pipelines'] or { return }
	if value is []toml.Any {
		for index, spec_any in value {
			if spec_any is map[string]toml.Any {
				path := 'pipelines[${index}]'
				validate_keys(spec_any, path, ['id', 'group', 'ingress', 'match', 'transforms',
					'policies', 'egress'])!
				match_any := spec_any['match'] or { continue }
				if match_any is map[string]toml.Any {
					validate_keys(match_any, '${path}.match', ['methods', 'hosts', 'paths',
						'host_suffixes', 'source_cidrs', 'source_countries', 'path_regexp',
						'path_regexps', 'query', 'headers', 'metadata'])!
					validate_network_lists(match_any, ['host_suffixes', 'source_cidrs',
						'source_countries'])!
				}
			}
		}
	}
}

fn validate_array_specs(root map[string]toml.Any, key string, path string, allowed []string) ! {
	value := root[key] or { return }
	if value is []toml.Any {
		for index, spec_any in value {
			if spec_any is map[string]toml.Any {
				validate_keys(spec_any, '${path}[${index}]', allowed)!
			}
		}
	}
}

fn validate_network_lists(table map[string]toml.Any, keys []string) ! {
	for key in keys {
		items := table[key] or { continue }
		if items !is []toml.Any || items.array().len == 0 {
			return error('expected non-empty list: ' + key)
		}
		for item in items.array() {
			if item !is string || item.string() == '' { return error('invalid entry: ' + key) }
		}
	}
}
