module executor

import time

fn test_vjsx_backoff_caps_and_success_resets_only_streak() {
	mut h := VjsxLaneHealth{}
	now := u64(1000)
	for i, delay in [0, 0, 1, 2, 4, 8, 16, 30, 30] {
		h.begin(now)
		h.fail('inproc_vjsx_executor_execution_timeout', now)
		h.fail('inproc_vjsx_executor_cancelled', now)
		assert h.stats.failures == i + 1
		assert h.stats.execution_timeouts == i + 1
		if delay == 0 {
			assert !h.cooling(now)
		} else {
			assert h.cooling(now + u64(delay) * 1000000000 - 1)
			assert !h.cooling(now + u64(delay) * 1000000000)
		}
	}
	h.begin(now)
	h.success(0)
	assert h.stats.consecutive_failures == 0
	assert !h.cooling(now)
	assert h.stats.failures == 9
	assert h.stats.backoff_activations == 7
}

fn test_vjsx_cooling_lane_skipped_and_affinity_fails_fast() ! {
	e := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{ thread_count: 2 })
	defer { e.close() }
	mut state := e.state
	state.mu.@lock()
	state.lane_health[0].retry_ns = time.sys_mono_now() + 30000000000
	state.mu.unlock()
	assert e.http_load_snapshot().usable == 1
	lane := e.acquire_next_lane(0)!
	assert lane.id == 'lane_1'
	e.release_lane(lane.id)
	mut failure := ''
	e.acquire_lane_by_id('lane_0', 1000) or { failure = err.msg() }
	assert failure == 'inproc_vjsx_executor_lane_backoff'
	assert e.http_load_snapshot().occupied == 0
}

fn test_vjsx_waiter_rechecks_when_backoff_expires_without_release() ! {
	e := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{ thread_count: 2 })
	defer { e.close() }
	busy := e.acquire_lane_by_id('lane_0', 0)!
	defer { e.release_lane(busy.id) }
	mut state := e.state
	state.mu.@lock()
	state.lane_health[1].retry_ns = time.sys_mono_now() + 50000000
	state.mu.unlock()
	start := time.sys_mono_now()
	lane := e.acquire_next_lane(2000)!
	defer { e.release_lane(lane.id) }
	assert lane.id == 'lane_1'
	assert time.sys_mono_now() - start < 1000000000
}

fn test_vjsx_mailbox_rejects_cooling_affinity_without_stranding_claim() {
	e := new_inproc_vjsx_executor(VjsxRuntimeFacadeConfig{ thread_count: 2 })
	defer { e.close() }
	mut state := e.state
	state.mu.@lock()
	state.lane_health[0].retry_ns = time.sys_mono_now() + 30000000000
	state.websocket_affinity_lane_by_key['key'] = 'lane_0'
	state.mu.unlock()
	task := InProcVjsxWebSocketTask{
		app:          NoOpAppFacade{}
		affinity_key: 'key'
		slot:         &InProcVjsxWebSocketTaskSlot{ control: &ExecutorTaskControl{} }
		done:         chan bool{cap: 1}
		started:      chan bool{cap: 1}
	}
	e.enqueue_websocket_mailbox_task(task)
	e.try_schedule_websocket_mailboxes()
	assert task.slot.control.reason == 'inproc_vjsx_executor_lane_backoff'
	assert state.tasks.len == 0
	assert state.websocket_mailbox_running_by_key.len == 0
	assert state.websocket_mailbox_by_key.len == 0
}
