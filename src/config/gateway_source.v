module config

import netmatch
import regex
import runtime_plan

fn compile_gateway_sources(cfg V2Config, source_path string) !(&netmatch.CountryDB, map[string]bool) {
	mut geo := &netmatch.CountryDB(unsafe { nil })
	mut source_listeners := map[string]bool{}
	for p in cfg.pipelines {
		if p.match.source_countries.len > 0 || p.match.source_cidrs.len > 0 {
			ref := runtime_plan.parse_ref(p.ingress)!
			source_listeners[ref.id] = true
		}
		if p.match.source_countries.len > 0 && isnil(geo) {
			opts := cfg.network.geoip
			geo = netmatch.load_country(resolve_config_path(resolve_config_base_dir(source_path), opts.database), opts.sha256)!
		}
	}

	return geo, source_listeners
}

fn compile_gateway_conditions(cfg V2Config, spec V2PipelineSpec, ingress runtime_plan.ResourceRef, geo &netmatch.CountryDB) !&netmatch.Conditions {
	m := spec.match
	mut conditions := &netmatch.Conditions(unsafe { nil })
	if m.host_suffixes.len + m.source_cidrs.len + m.source_countries.len > 0 {
		if ingress.domain != .listener || cfg.listeners[ingress.id].protocol != 'http' {
			return error('network match requires an HTTP listener')
		}
		egress := runtime_plan.parse_ref(spec.egress)!
		if spec.id.ends_with('_fallback') || spec.id.ends_with('_assets') || (egress.domain != .listener && (egress.domain != .adapter || cfg.adapters[egress.id].kind !in [
			'http-handler',
			'static',
			'upload',
			'fixed-response',
			'relay-delivery',
			'provider-action',
		])) {
			return error('unsupported network route: ' + spec.id)
		}
		if m.paths.len == 0 && compile_v2_path_regexps(m).len == 0 {
			return error('network route requires match.paths or a regex: ' + spec.id)
		}
		for pattern in compile_v2_path_regexps(m) { regex.regex_opt(pattern)! }
		conditions = netmatch.conditions(m.host_suffixes, m.source_cidrs, m.source_countries, geo)!
	}

	return conditions
}
