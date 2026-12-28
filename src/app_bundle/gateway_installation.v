module app_bundle

import app_meta
import crypto.sha256
import encoding.base64
import json2 as json
import os
import runtime_plan
import toml

const gateway_include = 'include = ["gateway.routes.toml"]\n'
const gateway_filename = 'gateway.routes.toml'

struct GatewayFiles {
	view   GatewayView
	header string
	rules  string
}

fn gateway_engine(text string) !string {
	if !text.contains('builtin:acme') { return '' }
	doc := toml.parse_text(text)!
	for id, engine in doc.value('engines').as_map() {
		if engine.value('entry').string() == 'builtin:acme' && (text.contains(gateway_marker)
			|| text.starts_with(gateway_include) || doc.value('pipelines').array().any(it.value('id').string().starts_with(id + '.route'))) {
			if !valid_component_id(id) { return error('invalid_gateway') }
			return id
		}
	}
	return ''
}

// Older component updates re-encoded TOML and stripped comments. Reconstruct
// the boundary only if the entire generated part round-trips, including order.
fn gateway_files(entry string, separate string, name string) !GatewayFiles {
	split := entry.starts_with(gateway_include)
	if split && !separate.starts_with(gateway_marker) { return error('invalid_gateway') }
	text := if split { entry[gateway_include.len..] + separate } else { entry }
	view := parse_gateway(text, name)!
	mut header := text.all_before(gateway_marker)
	mut rules := text[header.len..]
	if rules == '' {
		mut doc := toml.parse_text(text)!.to_any().as_map()
		doc.delete('pipelines')
		doc.delete('adapters')
		engine := doc['engines']!.as_map()[name]!
		doc['engines'] = toml.Any({
			name: engine
		})
		header = encode_config(doc)!
		original := encode_config(toml.parse_text(text)!.to_any().as_map())!
		for legacy in [false, true] {
			rendered := render_gateway_rules(name, view.zone, view.port, view.redirect, view.routes, legacy)!
			if encode_config(toml.parse_text(header + rendered)!.to_any().as_map())! == original {
				rules = rendered
				break
			}
		}
		if rules == '' { return error('gateway_custom_routes') }
	}
	if toml.parse_text(header)!.value_opt('include') != none {
		return error('gateway_custom_routes')
	}
	return GatewayFiles{ header: header, rules: rules, view: GatewayView{ ...view, migrate: !split, revision: sha256.hexhash(entry + '\x00' + separate) } }
}

fn installed_gateway(root string, record Installation) !GatewayFiles {
	entry := os.read_file(safe_target(root, record.entry)!)!
	name := gateway_engine(entry)!
	if name == '' { return GatewayFiles{} }
	route_path := 'apps/' + record.component + '/' + gateway_filename
	mut separate := ''
	if entry.starts_with(gateway_include) {
		if !record.files.any(it.path == route_path) { return error('gateway_untracked_routes') }
		separate = os.read_file(safe_target(root, route_path)!)!
	}
	if !record.files.any(it.path == record.entry && it.hash == sha256.hexhash(entry))
		|| (separate != '' && !record.files.any(it.path == route_path && it.hash == sha256.hexhash(separate))) {
		return error('application_source_modified')
	}
	return gateway_files(entry, separate, name)!
}

pub fn gateway_snapshot(config_path string, identity ApplicationIdentity) !GatewayView {
	if identity.installation_id == '' { return GatewayView{} }
	root := os.dir(config_path)
	record := read_installation(root, identity.component)!
	if record.id != identity.installation_id || record.app_id != identity.app_id {
		return error('application_binding_mismatch')
	}
	files := installed_gateway(root, record)!
	return files.view
}

// Protocol 2 cannot be interpreted as a source deployment by older helpers.
pub struct GatewayChange {
pub:
	match_options bool
	timeout_options bool
	app_id   string
	revision string
	routes   []GatewayRoute
}

pub fn gateway_payload(id string, component string, installation string, change GatewayChange) !Payload {
	p := Payload{
		protocol:               2
		id:                     id
		component_id:           component
		target_installation_id: installation
		gateway:                change
		fingerprint:            sha256.hexhash(json.encode(change))
	}
	p.validate()!
	return p
}

fn gateway_file(path string, data string) File {
	return File{ path: path, data: base64.encode_str(data), hash: sha256.hexhash(data), mode: 0o600 }
}

// Older Workbench builds omit read_timeout_ms when serializing the whole
// table. Preserve the installed override by route identity, never by index or
// upstream (several paths can share one origin). A capable client can reset it.
fn (change GatewayChange) effective_routes(installed []GatewayRoute) []GatewayRoute {
	if change.timeout_options { return change.routes }
	mut timeouts := map[string]int{}
	for r in installed {
		if r.external && r.read_timeout_ms > 0 {
			timeouts[r.domain + r.path] = r.read_timeout_ms
		}
	}
	mut routes := change.routes.clone()
	for mut r in routes {
		if r.external && r.read_timeout_ms == 0 {
			domain := r.domain.trim_space().to_lower()
			path := r.path.trim_space().trim_right('/')
			r.read_timeout_ms = timeouts[domain + if path == '' { '/' } else { path }]
		}
	}
	return routes
}

fn gateway_candidate(input Payload, root string) !Payload {
	patch := input.protocol == 2
	if !patch && input.target_installation_id == '' && input.adopt_engines.len > 0 { return input }
	mut current := GatewayFiles{}
	mut record := Installation{}
	if input.target_installation_id != '' {
		record = read_installation(root, input.component_id)!
		if input.target_installation_id != record.id {
			return error('application_binding_mismatch')
		}
		current = installed_gateway(root, record)!
	}
	prefix := 'apps/' + input.component_id + '/'
	path := prefix + gateway_filename
	mut entry := input.component_entry
	mut files := input.files.clone()
	if patch {
		// A projected list is useful for inspection even when regenerating it
		// would drop unrecognized settings. Enforce this for older clients too.
		if current.view.read_only { return error('gateway_custom_routes') }
		if current.view.name == '' || input.gateway.app_id != record.app_id
			|| input.gateway.revision != current.view.revision {
			return error('gateway_preview_stale')
		}
		if !input.gateway.match_options && current.view.routes.any(it.exact || it.http_only) {
			return error('请升级 Workbench 以保留精确路径和 WebSocket 设置。')
		}
		entry = record.entry
		mut total := i64(0)
		for owned in record.files {
			if owned.path == entry || owned.path == path { continue }
			target := safe_target(root, owned.path)!
			if !os.is_file(target) || os.file_size(target) > 16 * 1024 * 1024 {
				return error('application_source_modified')
			}
			total += i64(os.file_size(target))
			if total > max_bytes { return error('application_bundle_too_large') }
			data := os.read_bytes(target)!
			if sha256.sum(data).hex() != owned.hash { return error('application_source_modified') }
			files << File{
				path: owned.path
				data: base64.encode(data)
				hash: owned.hash
				mode: if os.stat(target)!.mode & 0o111 != 0 {
					0o700
				} else {
					0o600
				}
			}
		}
		routes := input.gateway.effective_routes(current.view.routes)
		if routes != current.view.routes {
			current = GatewayFiles{ ...current, rules: gateway_rules(current.view.name, current.view.zone, current.view.port, current.view.redirect, routes)! }
		}
	} else {
		match_entry := files.filter(it.path == entry)
		if match_entry.len != 1 { return error('invalid_component_bundle') }
		raw := base64.decode_str(match_entry[0].data)
		name := gateway_engine(raw)!
		if name == '' && current.view.name == '' { return input }
		if input.target_installation_id != '' && (current.view.name == '' || name != current.view.name) {
			return error('gateway_identity_changed')
		}
		if input.configs.any(it != entry && it != path) || entry == path {
			return error('gateway_custom_routes')
		}
		if current.view.name == '' {
			if component_manifest(input)!.id == '' { return error('app_meta_required') }
			parts := files.filter(it.path == path)
			if parts.len > 0 && !raw.starts_with(gateway_include) {
				return error('gateway_custom_routes')
			}
			current = gateway_files(raw, if parts.len == 1 {
				base64.decode_str(parts[0].data)
			} else {
				''
			}, name)!
			if current.view.read_only { return error('gateway_custom_routes') }
		} else {
			// DNS credential declarations follow the target provider.
			meta := component_manifest(input)!
			old := app_meta.read(os.join_path(root, 'apps', record.component))!
			for i, file in files {
				if file.path == prefix + 'app.json' {
					files[i] = gateway_file(file.path, json.encode(app_meta.Manifest{ ...meta, credentials: old.credentials, credential_templates: old.credential_templates, variables: old.variables }))
				}
			}
		}
		files = files.filter(it.path != entry && it.path != path)
	}
	files << gateway_file(entry, gateway_include + current.header)
	files << gateway_file(path, current.rules)
	return Payload{
		id:                     input.id
		component_id:           input.component_id
		component_entry:        entry
		target_installation_id: input.target_installation_id
		files:                  files
		configs:                [entry, path]
		fingerprint:            if patch { record.fingerprint } else { input.fingerprint }
	}
}

// Validate against the target's compiled plan even when the caller is not Workbench.
fn validate_gateway_targets(plan runtime_plan.RuntimePlan, p Payload) ! {
	if p.protocol != 2 { return }
	for route in p.gateway.routes {
		if route.external || route.target == gateway_welcome_target { continue }
		listener := plan.listeners[route.target] or { return error('gateway_target_unavailable') }
		if listener.protocol != 'http' || listener.tls.enabled || !plan.pipelines.any(it.ingress.str() == 'listener:' + route.target) {
			return error('gateway_target_unavailable')
		}
		if control := plan.control.listener {
			if control.id == route.target { return error('gateway_target_unavailable') }
		}
	}
}
