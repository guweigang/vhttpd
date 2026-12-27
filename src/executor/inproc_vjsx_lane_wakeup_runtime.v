module executor

import time

// A callback scope belongs to one host/session, even when its timer generation
// and lane ID are reused by a replacement. All mutable fields use state.mu.
@[heap]
struct VjsxLaneWakeupOwner {
	state   &VjsxExecutorState @[required]
	lane_id string
mut:
	retired   bool
	published bool
	async_job ?&VjsxLaneWakeup
	poll_depth int
	poll_signal chan bool = chan bool{cap: 1}
	dispatch_signal chan bool = chan bool{cap: 1}
	dispatch_started bool
	queued_timer ?&VjsxLaneWakeup
	deferred_timer bool
	deferred_at i64
	deferred_generation u64
}

@[heap]
struct VjsxLaneWakeup {
	owner      &VjsxLaneWakeupOwner @[required]
	wake_at_ms i64
	generation u64
	host_async bool
mut:
	finished bool
}

fn (mut state VjsxExecutorState) new_lane_wakeup_owner(lane_id string) !&VjsxLaneWakeupOwner {
	state.mu.@lock()
	defer { state.mu.unlock() }
	if state.stopping { return error('inproc_vjsx_executor_closed') }
	if lane_id.trim_space() == '' { return error('inproc_vjsx_executor_invalid_lane') }
	if old := state.lane_wakeup_owners[lane_id] { state.retire_lane_wakeup_owner_locked(old) }
	owner := &VjsxLaneWakeupOwner{ state: unsafe { &state }, lane_id: lane_id }
	state.lane_wakeup_owners[lane_id] = owner
	return owner
}

fn (mut state VjsxExecutorState) retire_lane_wakeup_owner_locked(owner &VjsxLaneWakeupOwner) {
	mut retired := unsafe { owner }
	retired.retired = true
	retired.signal_dispatcher_locked()
	if current := state.lane_wakeup_owners[owner.lane_id] {
		if voidptr(current) == voidptr(owner) {
			state.lane_wakeup_owners.delete(owner.lane_id)
			state.lane_wakeup_by_id.delete(owner.lane_id)
		}
	}
}

fn (owner &VjsxLaneWakeupOwner) retire() {
	mut state := owner.state
	state.mu.@lock()
	defer { state.mu.unlock() }
	state.retire_lane_wakeup_owner_locked(owner)
}

// Reserve before spawn so close also waits for delayed task startup. Replacing
// a job invalidates its identity; identical time/generation values never alias.
fn (owner &VjsxLaneWakeupOwner) reserve(wake_at_ms i64, generation u64) ?&VjsxLaneWakeup {
	mut state := owner.state
	state.mu.@lock()
	defer { state.mu.unlock() }
	return owner.reserve_locked(wake_at_ms, generation)
}

fn (owner &VjsxLaneWakeupOwner) reserve_locked(wake_at_ms i64, generation u64) ?&VjsxLaneWakeup {
	mut state := owner.state
	if state.stopping || owner.retired { return none }
	current := state.lane_wakeup_owners[owner.lane_id] or { return none }
	if voidptr(current) != voidptr(owner) { return none }
	job := &VjsxLaneWakeup{ owner: owner, wake_at_ms: wake_at_ms, generation: generation }
	state.lane_wakeup_by_id[owner.lane_id] = job
	state.lane_wakeup_workers++
	return job
}

// A promise turn already pumps this lane and checks its deadline. Keep
// just the latest timer hint until the outermost turn yields the lane.
// Host async notifications remain independent of this timer slot.
fn (owner &VjsxLaneWakeupOwner) begin_poll() {
	mut state := owner.state
	state.mu.@lock()
	defer { state.mu.unlock() }
	mut target := unsafe { owner }
	target.poll_depth++
}

fn (owner &VjsxLaneWakeupOwner) end_poll() {
	mut state := owner.state
	state.mu.@lock()
	mut target := unsafe { owner }
	target.poll_depth--
	if target.poll_depth == 0 && target.async_job != none {
		target.ensure_dispatcher_locked()
	}
	if target.poll_depth != 0 || !target.deferred_timer {
		state.mu.unlock()
		return
	}
	target.deferred_timer = false
	job := owner.reserve_locked(target.deferred_at, target.deferred_generation) or {
		state.mu.unlock()
		return
	}
	target.queue_timer_locked(job)
	state.mu.unlock()
}

fn (owner &VjsxLaneWakeupOwner) schedule(wake_at_ms i64, generation u64) {
	mut state := owner.state
	state.mu.@lock()
	if owner.poll_depth > 0 && !owner.retired && !state.stopping {
		mut target := unsafe { owner }
		target.deferred_timer = true
		target.deferred_at = wake_at_ms
		target.deferred_generation = generation
		state.lane_wakeup_by_id.delete(owner.lane_id)
		target.signal_dispatcher_locked()
		state.mu.unlock()
		return
	}
	job := owner.reserve_locked(wake_at_ms, generation) or {
		state.mu.unlock()
		return
	}
	mut target := unsafe { owner }
	target.queue_timer_locked(job)
	state.mu.unlock()
}

// Completion callbacks run on I/O threads: only queue owner-scoped work here.
// Keep this slot separate from timer generations, so neither kind of wakeup
// replaces or cancels the other. Multiple completions share a pending job.
fn (owner &VjsxLaneWakeupOwner) schedule_async() {
	mut state := owner.state
	state.mu.@lock()
	if !state.stopping && !owner.retired && owner.poll_depth > 0 {
		// A signal only interrupts the idle wait. The completion itself stays
		// in the session queue, even if the Promise yields before draining it.
		select {
			owner.poll_signal <- true {}
			else {}
		}
	}
	if state.stopping || owner.retired || owner.async_job != none {
		state.mu.unlock()
		return
	}
	current := state.lane_wakeup_owners[owner.lane_id] or {
		state.mu.unlock()
		return
	}
	if voidptr(current) != voidptr(owner) { state.mu.unlock(); return }
	job := &VjsxLaneWakeup{owner: owner, host_async: true}
	mut target := unsafe { owner }
	target.async_job = job
	state.lane_wakeup_workers++
	target.ensure_dispatcher_locked()
	state.mu.unlock()
}

fn (owner &VjsxLaneWakeupOwner) cancel(generation u64) {
	mut state := owner.state
	state.mu.@lock()
	defer { state.mu.unlock() }
	if owner.retired { return }
	if owner.deferred_timer && owner.deferred_generation == generation {
		mut target := unsafe { owner }
		target.deferred_timer = false
	}
	if job := state.lane_wakeup_by_id[owner.lane_id] {
		if voidptr(job.owner) == voidptr(owner) && job.generation == generation {
			state.lane_wakeup_by_id.delete(owner.lane_id)
			owner.signal_dispatcher_locked()
		}
	}
}

// Called only while state.mu is held. Absence is explicit, with no dummy wakeup.
fn (job &VjsxLaneWakeup) current_locked() bool {
	state := job.owner.state
	if state.stopping || job.owner.retired || job.finished { return false }
	if job.host_async {
		current := job.owner.async_job or { return false }
		return voidptr(current) == voidptr(job)
	}
	current := state.lane_wakeup_by_id[job.owner.lane_id] or { return false }
	return voidptr(current) == voidptr(job)
}

fn (job &VjsxLaneWakeup) claim() bool {
	mut state := job.owner.state
	state.mu.@lock()
	defer { state.mu.unlock() }
	if !job.current_locked() || !job.owner.published { return false }
	if job.host_async {
		mut owner := job.owner
		owner.async_job = none
	} else {
		state.lane_wakeup_by_id.delete(job.owner.lane_id)
	}
	return true
}

fn (mut job VjsxLaneWakeup) finish() {
	mut state := job.owner.state
	state.mu.@lock()
	defer { state.mu.unlock() }
	job.finish_locked()
}

fn (mut job VjsxLaneWakeup) finish_locked() {
	mut state := job.owner.state
	if job.finished { return }
	if current := job.owner.async_job {
		if voidptr(current) == voidptr(&job) {
			mut owner := job.owner
			owner.async_job = none
		}
	}
	if current := state.lane_wakeup_by_id[job.owner.lane_id] {
		if voidptr(current) == voidptr(&job) { state.lane_wakeup_by_id.delete(job.owner.lane_id) }
	}
	job.finished = true
	state.lane_wakeup_workers--
}

fn (job &VjsxLaneWakeup) deliver() {
	mut active := unsafe { job }
	defer { active.finish() }
	mut state := job.owner.state
	for {
		state.mu.@lock()
		current := job.current_locked()
		published := job.owner.published
		state.mu.unlock()
		if !current { return }
		remaining := job.wake_at_ms - time.now().unix_milli()
		if remaining <= 0 && published { break }
		time.sleep(time.millisecond * if remaining > 0 && remaining < 10 { remaining } else { 10 })
	}
	if !job.claim() { return }
	exec := InProcVjsxExecutor{ state: state }
	lane := exec.lane_snapshot_by_id(job.owner.lane_id) or { return }
	exec.request_lane_pump_owned(lane, job.owner) or {} // stop closes task admission
}

// One dispatcher per live session. Only the slots carry work. The buffered
// signal tells the dispatcher to recheck them and may safely coalesce.
fn (owner &VjsxLaneWakeupOwner) signal_dispatcher_locked() {
	if !owner.dispatch_started { return }
	select {
		owner.dispatch_signal <- true {}
		else {}
	}
}

fn (mut owner VjsxLaneWakeupOwner) ensure_dispatcher_locked() {
	if !owner.dispatch_started {
		mut state := owner.state
		if state.stopping || owner.retired { return }
		owner.dispatch_started = true
		state.lane_wakeup_dispatchers++
		go owner.dispatch_wakeups()
	} else {
		owner.signal_dispatcher_locked()
	}
}

fn (mut owner VjsxLaneWakeupOwner) queue_timer_locked(job &VjsxLaneWakeup) {
	if mut previous := owner.queued_timer { previous.finish_locked() }
	owner.queued_timer = job
	owner.ensure_dispatcher_locked()
}

fn (mut owner VjsxLaneWakeupOwner) dispatch_wakeups() {
	mut state := owner.state
	for {
		state.mu.@lock()
		if state.stopping || owner.retired {
			if mut timer := owner.queued_timer { timer.finish_locked() }
			owner.queued_timer = none
			if mut completion := owner.async_job { completion.finish_locked() }
			state.lane_wakeup_dispatchers--
			state.mu.unlock()
			return
		}
		mut delay := i64(-1)
		if mut timer := owner.queued_timer {
			if !timer.current_locked() {
				timer.finish_locked()
				owner.queued_timer = none
			} else {
				delay = timer.wake_at_ms - time.now().unix_milli()
				if owner.published && delay <= 0 {
					owner.queued_timer = none
					state.mu.unlock()
					timer.deliver()
					continue
				}
			}
		}
		if owner.published && owner.poll_depth == 0 {
			if completion := owner.async_job {
				state.mu.unlock()
				completion.deliver()
				continue
			}
		}
		if !owner.published { delay = 10 }
		state.mu.unlock()
		if delay < 0 {
			_ := <-owner.dispatch_signal
		} else {
			// Recheck wall-clock deadlines after clock corrections.
			select {
				_ := <-owner.dispatch_signal {}
				time.Duration(if delay > 1000 { i64(1000) } else { delay }) * time.millisecond {}
			}
		}
	}
}
