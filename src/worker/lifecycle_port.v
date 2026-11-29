module worker

import executor

// A pool only needs an event sink from its host, not the application itself.
pub struct LifecyclePort {
pub:
	emit_fn fn (string, map[string]string) = discard_lifecycle_event
	sink    ?executor.LifecycleEventSink
}

fn discard_lifecycle_event(_kind string, _fields map[string]string) {}

pub fn (port LifecyclePort) emit(kind string, fields map[string]string) {
	if mut sink := port.sink {
		sink.emit(kind, fields)
		return
	}
	port.emit_fn(kind, fields)
}
