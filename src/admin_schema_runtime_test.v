module main

fn test_admin_schema_catalog_exposes_core_domains() {
	catalog := admin_schema_catalog()
	domains := catalog.domains.map(it.id)
	assert domains.contains('listeners')
	assert domains.contains('resources')
	assert domains.contains('engines')
	assert domains.contains('adapters')
	assert domains.contains('transforms')
	assert domains.contains('pipelines')
	assert domains.contains('relays')
}

fn test_admin_schema_kind_lookup_exposes_adapter_fields() {
	relay := admin_schema_kind('adapters', 'relay-delivery') or { panic('missing relay adapter schema') }
	fields := relay.fields.map(it.name)
	assert fields.contains('kind')
	assert fields.contains('options.target')
	assert fields.contains('options.route')
	assert fields.contains('options.completion_mode')

	target := relay.fields.filter(it.name == 'options.target')[0]
	assert target.required
	assert target.ref_domain == 'relay'
}

fn test_admin_schema_provider_runtime_hooks_are_editable() {
	provider := admin_schema_kind('providers', 'runtime') or { panic('missing provider schema') }
	fields := provider.fields.map(it.name)
	assert fields.contains('runtime.protocol')
	assert fields.contains('runtime.plugin')
	assert fields.contains('runtime.engine')
	assert fields.contains('hooks')
}

fn test_admin_schema_fixed_response_exposes_content_type_and_preset() {
	fixed := admin_schema_kind('adapters', 'fixed-response') or {
		panic('missing fixed-response adapter schema')
	}
	fields := fixed.fields.map(it.name)
	assert fields.contains('options.status')
	assert fields.contains('options.body')
	assert fields.contains('options.location')
	assert fields.contains('options.content_type')
	assert fields.contains('options.preset')
	preset := fixed.fields.filter(it.name == 'options.preset')[0]
	assert preset.options == ['welcome']
}

fn test_static_adapter_schema_exposes_optional_index() {
	files := admin_schema_kind('adapters', 'static') or { panic('missing static adapter schema') }
	index := files.fields.filter(it.name == 'index')
	assert index.len == 1
	assert index[0].type_ == 'string'
	assert !index[0].required
	assert index[0].default == ''
}
