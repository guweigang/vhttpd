module executor

import time

// Only sampled requests own a profile. Like HttpRequestTiming, it is confined
// to synchronous dispatch and never passed through the worker wire protocol.
@[heap]
pub struct HttpProfile {
pub mut:
	stages_ns map[string]i64
}

// Each scope has its own cursor, so forwarded requests and nested dispatch do
// not overwrite the enclosing interval. Repeated attempts accumulate.
pub struct HttpPhaseClock {
mut:
	profile ?&HttpProfile
	stage   string
	started i64
}

pub fn http_phase_clock(timing ?&HttpRequestTiming) HttpPhaseClock {
	if t := timing {
		return HttpPhaseClock{ profile: t.profile }
	}
	return HttpPhaseClock{}
}

pub fn (mut clock HttpPhaseClock) next(stage string) {
	mut profile := clock.profile or { return }
	now := time.sys_mono_now()
	if clock.stage != '' {
		profile.stages_ns[clock.stage] += now - clock.started
	}
	clock.started = now
	clock.stage = stage
}

pub fn (mut clock HttpPhaseClock) finish() {
	if clock.stage != '' { clock.next('') }
}
