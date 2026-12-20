module worker

import executor

@[heap]
struct LifecycleSinkProbe {
mut:
	kinds       []string
	last_fields map[string]string
}

fn (mut probe LifecycleSinkProbe) emit(kind string, fields map[string]string) {
	probe.kinds << kind
	probe.last_fields = fields.clone()
}

fn test_typed_lifecycle_sink_preserves_events_without_native_callbacks() {
	mut probe := &LifecycleSinkProbe{}
	port := LifecyclePort{
		sink:    executor.LifecycleEventSink(probe)
		emit_fn: fn (_ string, _ map[string]string) { panic('unexpected legacy callback') }
	}
	port.emit('worker.started', {
		'socket': 'original'
	})
	assert probe.kinds == ['worker.started']
	assert probe.last_fields['socket'] == 'original'
}

fn test_typed_lifecycle_sink_is_retained_by_backend_start_and_stop() {
	mut probe := &LifecycleSinkProbe{}
	mut state := &WorkerState{}
	port := LifecyclePort{ sink: executor.LifecycleEventSink(probe) }
	base := executor.disabled_executor_lifecycle()
	lifecycle := executor.LogicExecutorLifecycle{
		...base
		start_fn: fn (mut ctx executor.LifecycleRuntimeContext) { ctx.emit_event('started', {}) }
		stop_fn:  fn (mut ctx executor.LifecycleRuntimeContext) { ctx.emit_event('stopped', {}) }
	}
	state.start_backend(lifecycle, port)
	state.stop_backend(lifecycle, port)
	assert probe.kinds == ['started', 'stopped']
}

fn test_lifecycle_port_retains_legacy_callback_support() {
	events := chan string{cap: 1}
	port := LifecyclePort{ emit_fn: fn [events] (kind string, _ map[string]string) {
		events <- kind
	} }
	port.emit('worker.started', {})
	assert <-events == 'worker.started'
}

fn test_failed_selection_samples_are_independent_and_keep_exact_counts() {
	mut state := &WorkerState{ worker_backend: WorkerBackendRuntime{ sockets: ['busy'], autostart: true } }
	mut probe := &LifecycleSinkProbe{}
	port := LifecyclePort{ sink: executor.LifecycleEventSink(probe) }
	for _ in 0 .. 100 {
		WorkerBackendQueueMetrics.note_rejected_state(mut state)
		state.emit_selection_failure(port, 'php', 'worker queue full')
	}
	assert probe.kinds == ['worker.select.failed']
	assert probe.last_fields['diagnostics_json'] == '[]'
	assert probe.last_fields['queue_json'].contains('queue_depth')
	assert state.metrics().queue_rejected_total == 100
	state.emit_selection_failure(port, 'php', 'worker queue timeout: all workers busy')
	state.emit_selection_failure(port, 'php', 'worker_backend_stopping')
	assert probe.kinds.len == 3
	state.failure_samples[0].next_ns = 0
	state.emit_selection_failure(port, 'php', 'worker queue full')
	assert probe.last_fields['suppressed'] == '99'
	assert probe.kinds.len == 4
}
