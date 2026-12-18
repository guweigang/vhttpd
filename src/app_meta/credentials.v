module app_meta

import json2 as json

pub struct CredentialRequirement {
pub:
	kind        string @[json: 'type']
	required    bool
	description string
}

pub struct CredentialTemplate {
pub:
	name   string
	fields map[string]CredentialField
}

pub struct CredentialField {
pub:
	label    string
	required bool
	secret   bool = true
}

pub struct DnsCredential {
pub:
	kind      string @[json: 'type']
	resources []string
}

const templates_json = $embed_file('@VMODROOT/src/app_meta/credential_templates.json')
const dns_providers_json = $embed_file('@VMODROOT/src/app_meta/dns_providers.json')

pub fn dns_providers() !map[string]DnsCredential {
	return json.decode[map[string]DnsCredential](dns_providers_json.to_string())
}

pub fn dns_option(field string) string {
	mut option := 'dns_'
	for ch in field.trim_right('?').bytes() {
		if ch.is_capital() { option += '_' }
		option += ch.ascii_str().to_lower()
	}
	return option
}

pub fn (m Manifest) templates() !map[string]CredentialTemplate {
	mut result := json.decode[map[string]CredentialTemplate](templates_json.to_string())!
	for id, template in m.credential_templates {
		if id in result { return error('app_meta_credential_template_conflict') }
		result[id] = template
	}
	return result
}

pub fn valid_profile_id(id string) bool {
	return id.len > 0 && id.len <= 64 && id[0].is_alnum() && id == id.to_lower() && id.bytes().all(it.is_alnum() || it in [
		`-`,
		`_`,
	])
}

pub fn (m Manifest) validate_credentials() ! {
	if m.credentials.len == 0 && m.credential_templates.len == 0 { return }
	if m.credentials.len > 64 || m.credential_templates.len > 32 {
		return error('app_meta_credential_limit')
	}
	templates := m.templates()!
	for id, t in m.credential_templates {
		if !valid_profile_id(id) || t.name.len > 128 || t.fields.len == 0 || t.fields.len > 32 {
			return error('app_meta_invalid_template')
		}
		for field, f in t.fields {
			if !valid_variable_name(field) || field in ['__proto__', 'constructor', 'prototype'] || f.label.len > 128 {
				return error('app_meta_invalid_credential_field')
			}
		}
	}
	for alias, req in m.credentials {
		if !valid_variable_name(alias) || req.kind !in templates || req.description.len > 512 {
			return error('app_meta_invalid_credential')
		}
	}
}

fn validate_credential_json(key string, raw json.Any) ! {
	if raw !is map[string]json.Any { return error('app_meta_invalid_credential') }
	for _, decl in raw {
		if decl !is map[string]json.Any { return error('app_meta_invalid_credential') }
		for k, v in decl {
			if key == 'credentials' {
				if k in ['type', 'description'] && v is string { continue }
				if k == 'required' && v is bool { continue }
			} else {
				if k == 'name' && v is string { continue }
				if k == 'fields' && v is map[string]json.Any {
					for _, field in v {
						if field !is map[string]json.Any {
							return error('app_meta_invalid_credential_field')
						}
						for name, setting in field {
							if name == 'label' && setting is string { continue }
							if name in ['secret', 'required'] && setting is bool { continue }
							return error('app_meta_invalid_credential_field')
						}
					}
					continue
				}
			}
			return error('app_meta_invalid_credential')
		}
	}
}
