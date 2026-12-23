module main

import executor
import hash.fnv1a
import json2 as json
import os
import strconv

const http_profile_every = parse_http_profile_every(os.getenv('VHTTPD_HTTP_PROFILE_EVERY'))

fn parse_http_profile_every(value string) u64 {
	if value == '' || !value.is_int() { return 0 }
	return strconv.parse_uint(value, 10, 64) or { 0 }
}

fn profile_http_request(id string, every u64) bool {
	return every > 0 && (every == 1 || fnv1a.sum64_string(id) % every == 0)
}

struct HttpProfileSample {
	observation_id string
	listener       string
	pipeline       string
	status         int
	total_ns       i64
	stages_ns      map[string]i64
}

// Do not log URLs, request headers, bodies or caller-controlled trace IDs.
fn http_profile_line(timing &executor.HttpRequestTiming, id string, listener string, pipeline string, status int, total_ns i64) string {
	mut profile := timing.profile or { return '' }
	if timing.queue_observed { profile.stages_ns['vjsx_queue'] = timing.queue_ns }
	if timing.adapter_observed { profile.stages_ns['adapter'] = timing.adapter_ns }
	return '[http.profile] ' + json.encode(HttpProfileSample{
		observation_id: id
		listener:       listener
		pipeline:       pipeline
		status:         status
		total_ns:       total_ns
		stages_ns:      profile.stages_ns
	}, escape_unicode: true)
}
