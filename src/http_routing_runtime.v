module main

import cachex
import crypto.sha256
import dispatch
import json2 as json
import net.http
import netmatch
import os
import regex
import upstream.transport
import worker

pub struct RuntimeRouteRule {
pub mut:
	network                         &netmatch.Conditions = unsafe { nil } @[skip]
	pipeline_id                     string
	pipeline_group                  string
	ingress_id                      string
	egress_ref                      string
	forward_listener                string
	policy_refs                     []string
	transform_refs                  []string
	upload_completed_transform_refs []string
	match_method                    []string
	match_host                      []string
	match_path                      []string
	match_path_regexp               string
	match_path_regexps              []string
	match_headers                   map[string]string
	match_query                     map[string][]string
	re                              regex.RE
	res                             []regex.RE
	executor                        string
	engine_id                       string
	rewrite                         string
	rewrite_strip_prefix            string
	root                            string
	static_index                    string
	cache_control                   string
	response_cache_ttl_ms           int
	cache_bypass_cookie_patterns    []string
	cache_ignore_cookie_patterns    []string
	response_headers                map[string]string
	max_body_bytes                  int
	required_headers                map[string]string
	denied_query_patterns           map[string]string
	upload_dir                      string
	on_completed                    string
	upload_completed_ingress_ref    string
	upload_completed_pipeline_id    string
	upload_completed_engine_ids     []string
	status                          int
	location                        string
	append_request_uri              bool
	cache_vary_ip                   bool
	cache_vary_country              bool
	content_type                    string
	body                            string
}

struct EdgeCachedHttpResponse {
pub:
	status        int
	content_type  string
	cache_control string
	body          string
}

struct HttpRoutingRuntime {
pub:
	source_enabled bool
	cache_geo      &netmatch.CountryDB = unsafe { nil } @[skip]
	listener_id   string
	rules         []RuntimeRouteRule
	document_root string
	assets_root   string
	worker_root   string
}

fn HttpRoutingRuntime.new(source_enabled bool, cache_geo &netmatch.CountryDB, listener_id string, rules []RuntimeRouteRule, assets_root string, worker_root string, primary_env map[string]string, additional_workers map[string]&worker.WorkerState) HttpRoutingRuntime {
	return HttpRoutingRuntime{
		source_enabled: source_enabled
		cache_geo:      cache_geo
		listener_id:    listener_id
		rules:          rules
		document_root:  http_routing_document_root(assets_root, primary_env, additional_workers)
		assets_root:    assets_root
		worker_root:    worker_root
	}
}

fn http_routing_document_root(assets_root string, primary_env map[string]string, additional_workers map[string]&worker.WorkerState) string {
	if assets_root != '' {
		return assets_root
	}
	for key in ['DOCUMENT_ROOT', 'VPHP_WP_ROOT'] {
		if root := primary_env[key] {
			if root != '' {
				return root
			}
		}
	}
	for _, state in additional_workers {
		env := state.env_snapshot()
		for key in ['DOCUMENT_ROOT', 'VPHP_WP_ROOT'] {
			if root := env[key] {
				if root != '' {
					return root
				}
			}
		}
	}
	return ''
}

fn (rt HttpRoutingRuntime) match_http_request(method string, path string, query map[string]string) ?RuntimeRouteRule {
	for rule in rt.rules {
		if rule.matches_http_request(method, path, query) {
			return rule
		}
	}
	return none
}

fn (rt HttpRoutingRuntime) match_compiled_http_exchange(exchange dispatch.Exchange) ?RuntimeRouteRule {
	if rt.source_enabled { return rt.match_with_source(exchange, none) }
	request := dispatch.request_payload(exchange) or { return none }
	mut host := ''
	mut read_host := false
	for i in 0 .. rt.rules.len {
		rule := &rt.rules[i]
		if !read_host && (rule.match_host.len > 0 || !isnil(rule.network)) {
			host = exchange.headers['host'] or { '' }
			read_host = true
		}
		if rule.http_conditions(request.method, request.path, request.query, exchange.headers, host) != .matched {
			continue
		}
		if !isnil(rule.network) {
			mut facts := netmatch.Facts{ source: netmatch.Trust{}.resolve(request.remote_addr, []) }
			if dispatch.network_result(rule.network, host, mut facts) != .matched {
				continue
			}
		}
		return *rule
	}
	return none
}

fn (rt HttpRoutingRuntime) match_with_source(exchange dispatch.Exchange, facts ?&netmatch.Facts) ?RuntimeRouteRule {
	request := dispatch.request_payload(exchange) or { return none }
	mut resolved := facts or { &netmatch.Facts{ source: netmatch.Trust{}.resolve(request.remote_addr, []) } }
	mut host := ''
	mut read_host := false
	for i in 0 .. rt.rules.len {
		rule := &rt.rules[i]
		if !read_host && (rule.match_host.len > 0 || !isnil(rule.network)) {
			host = exchange.headers['host'] or { '' }
			read_host = true
		}
		if rule.http_conditions(request.method, request.path, request.query, exchange.headers, host) == .matched
			&& (isnil(rule.network) || dispatch.network_result(rule.network, host, mut resolved) == .matched) {
			return *rule
		}
	}
	return none
}

fn (rt HttpRoutingRuntime) static_root(rule RuntimeRouteRule) string {
	if rule.root != '' {
		return rule.root
	}
	if rt.assets_root != '' {
		return rt.assets_root
	}
	return rt.worker_root
}

// Capture the partition once, before dispatch. Forwarded requests can inherit
// source facts even when the destination has no source rules of its own.
fn (rt HttpRoutingRuntime) response_cache_key(rule RuntimeRouteRule, method string, target string, original string, scheme string, host string, facts ?&netmatch.Facts) string {
	base := route_response_cache_key(method, target)
	// Use the final route for every cacheable request, including plain HTTP routes.
	// Empty dimensions cannot collide with a requested but unresolved value.
	mut ip := ''
	mut country := ''
	if rule.cache_vary_ip || rule.cache_vary_country {
		mut resolved := facts or { return '' }
		if rule.cache_vary_ip {
			ip = resolved.source.ip
			if ip == '' { return '' }
		}
		if rule.cache_vary_country {
			if isnil(rt.cache_geo) { return '' }
			country = resolved.source_country(rt.cache_geo)
			if country == '' { return '' }
		}
	}
	partition := json.encode([rt.listener_id, rule.pipeline_id, rule.egress_ref, scheme, host,
		original, base, ip, country])
	return 'gateway-v2:' + sha256.hexhash(partition)
}

fn (rt HttpRoutingRuntime) response_cache_get(mut cache cachex.Runtime, key string) ?EdgeCachedHttpResponse {
	if key == '' || !cache.enabled { return none }
	raw := cache.get_value('edge.response', key) or { return none }
	return json.decode[EdgeCachedHttpResponse](raw) or { none }
}

fn (rt HttpRoutingRuntime) response_cache_set(mut cache cachex.Runtime, rule RuntimeRouteRule, key string, cached EdgeCachedHttpResponse) bool {
	if key == '' || rule.response_cache_ttl_ms <= 0 || !cache.enabled { return false }
	return cache.set_value('edge.response', key, json.encode(cached,
		escape_unicode: true
		time_as_unix:   true
	), i64(rule.response_cache_ttl_ms))
}

fn match_path(pattern string, path string) bool {
	if pattern == '*' {
		return true
	}
	// Borrow only for the comparison. The wildcard guarantees the slice bounds.
	if pattern.starts_with('*') {
		return path.ends_with(pattern.substr_unsafe(1, pattern.len))
	}
	if pattern.ends_with('*') {
		return path.starts_with(pattern.substr_unsafe(0, pattern.len - 1))
	}
	return path == pattern
}

fn match_query(pattern string, value string) bool {
	if pattern == '*' {
		return value != ''
	}
	return value == pattern
}

fn (r RuntimeRouteRule) matches(path string) bool {
	return r.matches_request(path, map[string]string{})
}

fn (r RuntimeRouteRule) matches_request(path string, query map[string]string) bool {
	return r.matches_http_request('', path, query)
}

fn (r RuntimeRouteRule) matches_http_request(method string, path string, query map[string]string) bool {
	return r.matches_compiled_http_request(method, path, query, map[string]string{})
}

fn (r RuntimeRouteRule) matches_compiled_http_request(method string, path string, query map[string]string, headers map[string]string) bool {
	return r.http_match_result(method, path, query, headers) == .matched
}

// The request path and Explain use the same short-circuit order.
fn (r RuntimeRouteRule) http_match_result(method string, path string, query map[string]string, headers map[string]string) dispatch.HttpMatchResult {
	result := r.http_conditions(method, path, query, headers, headers['host'])
	if result != .matched || isnil(r.network) { return result }
	mut empty := netmatch.Facts{}
	return dispatch.network_result(r.network, headers['host'], mut empty)
}

fn (r &RuntimeRouteRule) http_conditions(method string, path string, query map[string]string, headers map[string]string, host string) dispatch.HttpMatchResult {
	if !netmatch.matches_any(r.match_method, method) {
		return .method
	}
	if r.match_host.len > 0 {
		// An exact authority with alphanumeric endpoints cannot be changed by trim_space.
		// Keep the general matcher for case folding, wildcards and padded patterns.
		first := r.match_host[0]
		if !(first == host && host.len > 0 && host[0].is_alnum() && host[host.len - 1].is_alnum())
			&& !netmatch.matches_any(r.match_host, host) {
			return .host
		}
	}
	mut path_matched := false
	if r.match_path_regexps.len > 0 {
		for compiled in r.res {
			mut re_mutable := compiled
			start, _ := re_mutable.find(path)
			if start >= 0 {
				path_matched = true
				break
			}
		}
	} else if r.match_path_regexp != '' {
		mut re_mutable := r.re
		start, _ := re_mutable.find(path)
		if start >= 0 {
			path_matched = true
		}
	}
	if !path_matched && r.match_path.len > 0 {
		for p in r.match_path {
			if match_path(p, path) {
				path_matched = true
				break
			}
		}
	}
	if !path_matched {
		return .path
	}
	for key, expected in r.match_headers {
		actual := headers[key.to_lower()] or { return .header }
		if !match_query(expected, actual) {
			return .header
		}
	}
	for key, expected_values in r.match_query {
		actual := query[key] or { return .query }
		if !match_query_values(expected_values, actual) {
			return .query
		}
	}
	return .matched
}

fn match_query_values(patterns []string, value string) bool {
	if patterns.len == 0 {
		return false
	}
	for pattern in patterns {
		if match_query(pattern, value) {
			return true
		}
	}
	return false
}

fn (r RuntimeRouteRule) rewrite_target(original_target string) string {
	if r.rewrite == '' {
		return original_target
	}
	request_path, query_string := transport.normalize_request_target(original_target)
	normalized_path := transport.normalize_path(request_path)
	mut remainder := normalized_path
	if r.rewrite_strip_prefix != '' && normalized_path.starts_with(r.rewrite_strip_prefix) {
		remainder = normalized_path[r.rewrite_strip_prefix.len..]
		if remainder == '' {
			remainder = '/'
		}
	}
	if !remainder.starts_with('/') {
		remainder = '/' + remainder
	}
	mut target := r.rewrite
	target = target.replace('$path_remainder', remainder)
	target = target.replace('$path', normalized_path)
	if target.contains('$query') {
		target = target.replace('$query', query_string)
	} else if query_string != '' {
		sep := if target.contains('?') { '&' } else { '?' }
		target += sep + query_string
	}
	return target
}

fn directory_slash_redirect_location(document_root string, normalized_path string, query_string string) ?string {
	if document_root == '' || normalized_path == '/' || normalized_path.ends_with('/') {
		return none
	}
	file_path := os.join_path(document_root, normalized_path.trim_left('/'))
	if !os.is_dir(file_path) {
		return none
	}
	mut location := normalized_path + '/'
	if query_string != '' {
		location += '?' + query_string
	}
	return location
}

fn route_response_cache_key(method string, target string) string {
	request_path, query_string := transport.normalize_request_target(target)
	normalized_path := transport.normalize_path(request_path)
	if query_string == '' {
		return '${method.to_upper()}:${normalized_path}'
	}
	return '${method.to_upper()}:${normalized_path}?${query_string}'
}

fn route_response_cache_cookie_pattern_matches(name string, pattern string) bool {
	clean_name := name.trim_space()
	clean_pattern := pattern.trim_space()
	if clean_pattern == '' {
		return false
	}
	if clean_pattern == '*' {
		return true
	}
	if !clean_pattern.contains('*') {
		return clean_name == clean_pattern
	}
	parts := clean_pattern.split('*')
	mut pos := 0
	if !clean_pattern.starts_with('*') {
		prefix := parts[0]
		if !clean_name.starts_with(prefix) {
			return false
		}
		pos = prefix.len
	}
	for idx, part in parts {
		if part == '' {
			continue
		}
		if idx == 0 && !clean_pattern.starts_with('*') {
			continue
		}
		found := clean_name[pos..].index(part) or { return false }
		pos += found + part.len
	}
	if !clean_pattern.ends_with('*') {
		suffix := parts[parts.len - 1]
		return clean_name.ends_with(suffix)
	}
	return true
}

fn route_response_cache_cookie_list_bypass_reason(cookie_header string, bypass_patterns []string, ignore_patterns []string) string {
	if cookie_header.trim_space() == '' {
		return ''
	}
	if bypass_patterns.len == 0 && ignore_patterns.len == 0 {
		return 'cookie'
	}
	for raw in cookie_header.split(';') {
		name := raw.all_before('=').trim_space()
		if name == '' {
			continue
		}
		mut ignored := false
		for pattern in ignore_patterns {
			if route_response_cache_cookie_pattern_matches(name, pattern) {
				ignored = true
				break
			}
		}
		if ignored {
			continue
		}
		for pattern in bypass_patterns {
			if route_response_cache_cookie_pattern_matches(name, pattern) {
				return 'cookie:${name}'
			}
		}
		return 'cookie:${name}'
	}
	return ''
}

fn route_response_cache_request_bypass_reason(rule RuntimeRouteRule, method string, req http.Request) string {
	if method.to_upper() !in ['GET', 'HEAD'] {
		return 'method'
	}
	headers := transport.header_map_from_request(req)
	if req.header.contains(.range) { return 'range' }
	// A cached JSON representation must not satisfy an EventSource request.
	if headers['last-event-id'] != '' || req.header.values(.accept).join(',').split(',').any(
		it.all_before(';').trim_space().to_lower() == 'text/event-stream') {
		return 'event_stream'
	}
	if headers['authorization'] != '' {
		return 'authorization'
	}
	if headers['cookie'] != '' {
		return route_response_cache_cookie_list_bypass_reason(headers['cookie'],
			rule.cache_bypass_cookie_patterns, rule.cache_ignore_cookie_patterns)
	}
	return ''
}

fn route_response_cache_store_bypass_reason_for_outcome(outcome dispatch.DeliveryOutcome) string {
	if outcome.status != 200 {
		return 'status'
	}
	for name, value in outcome.headers {
		lower := name.to_lower()
		if lower == 'set-cookie' {
			return 'set_cookie'
		}
		if lower == 'cache-control' {
			clean := value.to_lower()
			if clean.contains('no-store') {
				return 'no_store'
			}
			if clean.contains('no-cache') {
				return 'no_cache'
			}
			if clean.contains('private') {
				return 'private'
			}
			for directive in clean.split(',') {
				trimmed := directive.trim_space()
				if trimmed in ['max-age=0', 's-maxage=0'] {
					return trimmed.replace('-', '_').replace('=', '_')
				}
			}
		}
	}
	return ''
}

fn route_response_headers_have(headers map[string]string, name string) bool {
	expected := name.to_lower()
	for header_name, _ in headers {
		if header_name.to_lower() == expected {
			return true
		}
	}
	return false
}

fn apply_route_response_headers(mut ctx Context, rule RuntimeRouteRule) {
	for name, value in rule.response_headers {
		if name.trim_space() == '' {
			continue
		}
		ctx.set_custom_header(name, value) or {}
	}
}

fn route_required_headers_failure(rule RuntimeRouteRule, headers map[string]string) string {
	for name, expected in rule.required_headers {
		actual := headers[name.to_lower()] or { return name }
		if expected.trim_space() != '' && !match_query(expected, actual) {
			return name
		}
	}
	return ''
}

fn route_denied_query_failure(rule RuntimeRouteRule, query map[string]string) string {
	for name, pattern in rule.denied_query_patterns {
		actual := query[name] or { continue }
		if pattern.trim_space() == '' || match_query(pattern, actual) {
			return name
		}
	}
	return ''
}
