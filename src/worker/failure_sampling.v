module worker

import time
import json2 as json

struct FailureSample {
mut:
	next_ns    i64
	suppressed i64
}

// Bound both encoding and log volume independently for rejections, timeouts
// and other selection errors. Admission counters are updated on every request.
fn (mut state WorkerState) emit_selection_failure(port LifecyclePort, kind string, message string) {
	bucket := if message == 'worker queue full' {
		0
	} else if message.starts_with('worker queue timeout') {
		1
	} else {
		2
	}
	now := time.sys_mono_now()
	state.mu.@lock()
	if now < state.failure_samples[bucket].next_ns {
		state.failure_samples[bucket].suppressed++
		state.mu.unlock()
		return
	}
	suppressed := state.failure_samples[bucket].suppressed
	state.failure_samples[bucket] = FailureSample{ next_ns: now + time.second }
	state.mu.unlock()
	// Active socket probes belong to explicit readiness checks. A failure
	// sample uses only accounting state, never a dial or a process check.
	snapshot := state.metrics()
	port.emit('worker.select.failed', {
		'kind':             kind
		'error':            message
		'suppressed':       suppressed.str()
		'diagnostics_json': '[]'
		'queue_json':       json.encode(snapshot, escape_unicode: true, time_as_unix: true)
	})
}
