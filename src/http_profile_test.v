module main

import executor
import time

fn test_http_profile_sampling_is_opt_in_and_stable() {
	for raw in ['', '0', 'no', '0.01', '-1', '9999999999999999999999999'] {
		assert parse_http_profile_every(raw) == 0
	}
	assert !profile_http_request('http-1', 0)
	assert profile_http_request('http-1', 1)
	assert parse_http_profile_every('100') == 100
	mut sampled := 0
	for i in 0 .. 10000 {
		if profile_http_request('http-${i}', 100) { sampled++ }
	}
	assert sampled > 50 && sampled < 150
}

fn test_profile_intervals_are_local_and_container_scopes_are_independent() {
	timing := &executor.HttpRequestTiming{ profile: &executor.HttpProfile{} }
	mut outer := executor.http_phase_clock(timing)
	mut inner := executor.http_phase_clock(timing)
	outer.next('dispatch')
	inner.next('worker_select')
	time.sleep(time.millisecond)
	inner.finish()
	profile := timing.profile or { panic('profile missing') }
	first := profile.stages_ns['worker_select']
	assert first > 0
	inner.finish()
	assert profile.stages_ns['worker_select'] == first
	inner.next('worker_select')
	time.sleep(time.millisecond)
	inner.finish()
	outer.finish()
	assert profile.stages_ns['worker_select'] > first
	assert profile.stages_ns['dispatch'] >= profile.stages_ns['worker_select']
	assert http_profile_line(&executor.HttpRequestTiming{}, 'id', 'a', 'b', 500, 123) == ''
}
