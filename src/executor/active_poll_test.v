module executor

import time

fn test_active_poll_preserves_latest_timer_and_handles_cancellation() ! {
	mut state := &VjsxExecutorState{}
	owner := state.new_lane_wakeup_owner('poll')!
	at := time.now().unix_milli() + 60000
	owner.begin_poll()
	owner.begin_poll()
	for i in 1 .. 101 { owner.schedule(at + i, u64(i)) }
	owner.cancel(99)
	owner.end_poll()
	assert state.lane_wakeup_workers == 0
	owner.end_poll()
	state.mu.@lock()
	job := state.lane_wakeup_by_id['poll'] or { panic('missing wakeup') }
	assert job.generation == 100 && job.wake_at_ms == at + 100
	assert state.lane_wakeup_workers == 1
	state.mu.unlock()
	owner.begin_poll()
	owner.schedule(at, 101)
	owner.cancel(101)
	owner.end_poll()
	owner.begin_poll()
	owner.schedule(at, 102)
	owner.retire()
	owner.end_poll()
	deadline := time.now().add(time.second)
	for {
		state.mu.@lock()
		n := state.lane_wakeup_workers
		state.mu.unlock()
		if n == 0 { break }
		assert time.now() < deadline
		time.sleep(time.millisecond)
	}
	assert state.lane_wakeup_by_id.len == 0
}

fn test_active_poll_coalesces_completions_and_releases_dispatcher_on_retire() ! {
	mut state := &VjsxExecutorState{}
	owner := state.new_lane_wakeup_owner('completion')!
	owner.begin_poll()
	owner.begin_poll()
	for i in 0 .. 100 {
		owner.schedule_async()
		owner.schedule(time.now().unix_milli() + 60000, u64(i))
	}
	owner.end_poll()
	state.mu.@lock()
	assert state.lane_wakeup_dispatchers == 1
	assert state.lane_wakeup_workers == 1
	assert owner.poll_signal.len == 1
	assert owner.async_job != none
	state.mu.unlock()
	owner.end_poll()
	state.mu.@lock()
	assert state.lane_wakeup_dispatchers == 1
	assert state.lane_wakeup_workers == 2
	state.mu.unlock()
	owner.cancel(99)
	owner.retire()
	deadline := time.now().add(time.second)
	for {
		state.mu.@lock()
		done := state.lane_wakeup_dispatchers == 0 && state.lane_wakeup_workers == 0
		state.mu.unlock()
		if done { break }
		assert time.now() < deadline
		time.sleep(time.millisecond)
	}
}

fn test_retire_while_completion_waits_for_active_poll() ! {
	mut state := &VjsxExecutorState{}
	owner := state.new_lane_wakeup_owner('retiring')!
	owner.begin_poll()
	owner.schedule_async()
	owner.retire()
	owner.end_poll()
	exec := InProcVjsxExecutor{ state: state }
	exec.close()
	assert state.lane_wakeup_dispatchers == 0
	assert state.lane_wakeup_workers == 0
}

fn test_idle_dispatcher_interrupts_long_deadline_for_immediate_timer_and_completion() ! {
	mut state := &VjsxExecutorState{}
	mut owner := state.new_lane_wakeup_owner('idle')!
	defer { owner.retire() }
	state.mu.@lock()
	owner.published = true
	state.mu.unlock()
	for i in 1 .. 5 {
		owner.schedule(time.now().unix_milli() + 60000, u64(i))
		time.sleep(5 * time.millisecond)
		owner.schedule_async()
		owner.schedule(time.now().unix_milli() + 3, u64(i + 1))
		deadline := time.now().add(500 * time.millisecond)
		for {
			state.mu.@lock()
			done := state.lane_wakeup_workers == 0
			assert state.lane_wakeup_dispatchers == 1
			state.mu.unlock()
			if done { break }
			assert time.now() < deadline
			time.sleep(time.millisecond)
		}
	}
}
