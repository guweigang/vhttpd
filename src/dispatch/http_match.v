module dispatch

import netmatch

pub struct HttpMatch {
pub:
	methods []string
	hosts   []string
	paths   []string
	query   map[string][]string
	headers map[string]string
}

pub enum HttpMatchResult {
	matched
	method
	host
	path
	header
	query
	not_request
}

pub fn http_exchange_matches(exchange Exchange, matcher HttpMatch) bool {
	return http_match_result(exchange, matcher) == .matched
}

pub fn http_match_result(exchange Exchange, matcher HttpMatch) HttpMatchResult {
	if exchange.kind != .request {
		return .not_request
	}
	request := request_payload(exchange) or { return .not_request }
	if !netmatch.matches_any(matcher.methods, request.method) {
		return .method
	}
	if !netmatch.matches_any(matcher.hosts, exchange.headers['host']) {
		return .host
	}
	if !match_path_list(matcher.paths, request.path) {
		return .path
	}
	for key, expected_values in matcher.query {
		actual := request.query[key] or { return .query }
		if !match_value_patterns(expected_values, actual) {
			return .query
		}
	}
	for key, expected in matcher.headers {
		actual := exchange.headers[key.to_lower()] or { return .header }
		if !match_value_pattern(expected, actual) {
			return .header
		}
	}
	return .matched
}

pub fn match_value_patterns(patterns []string, value string) bool {
	if patterns.len == 0 {
		return false
	}
	for pattern in patterns {
		if match_value_pattern(pattern, value) {
			return true
		}
	}
	return false
}

pub fn request_payload(exchange Exchange) ?RequestPayload {
	match exchange.payload {
		RequestPayload {
			return exchange.payload
		}
		else {
			return none
		}
	}
}

pub fn match_value_pattern(pattern string, value string) bool {
	if pattern == '*' {
		return value != ''
	}
	return pattern == value
}

pub fn match_path_pattern(pattern string, path string) bool {
	if pattern == '*' {
		return true
	}
	if pattern.starts_with('*') {
		return path.ends_with(pattern.all_after('*'))
	}
	if pattern.ends_with('*') {
		return path.starts_with(pattern.all_before_last('*'))
	}
	return path == pattern
}

fn match_path_list(patterns []string, path string) bool {
	if patterns.len == 0 {
		return true
	}
	for pattern in patterns {
		if match_path_pattern(pattern, path) {
			return true
		}
	}
	return false
}
