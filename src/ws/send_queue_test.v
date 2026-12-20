module ws

import time

fn wait_for_backlog(q &SendQueue, count int, bytes int) {
	sw := time.new_stopwatch()
	for {
		q.mu.@lock()
		ready := q.waiting.len == count && q.bytes == bytes
		q.mu.unlock()
		if ready { return }
		assert sw.elapsed() < 2 * time.second
		time.sleep(time.millisecond)
	}
}

fn test_send_turns_are_fifo_and_charge_waiting_payloads() {
	mut q := &SendQueue{}
	assert q.enter(1)
	first := spawn q.enter(pending_byte_limit - 1)
	wait_for_backlog(q, 1, pending_byte_limit - 1)
	second := spawn q.enter(1)
	wait_for_backlog(q, 2, pending_byte_limit)
	assert !q.enter(1)
	q.leave()
	wait_for_backlog(q, 1, 1)
	assert first.wait()
	q.leave()
	assert second.wait()
	q.leave()
	assert !q.active
	assert q.bytes == 0
}

fn test_send_queue_count_limit_and_cancellation() {
	mut q := &SendQueue{}
	assert q.enter(0)
	for _ in 0 .. pending_message_limit {
		q.waiting << &WriteTurn{}
	}
	assert !q.enter(0)
	q.cancel()
	assert q.waiting.len == 0
	assert !q.enter(1)
	q.leave()
	assert !q.active
}

fn test_closing_cancels_waiters_before_active_writer_returns() {
	state := &DispatchConnState{ phase: .open }
	mut q := state.writes
	assert q.enter(1)
	job := spawn q.enter(7)
	wait_for_backlog(q, 1, 7)
	assert state.mark_closing()
	assert !job.wait()
	assert q.bytes == 0
	assert !q.enter(1)
	q.leave()
}

fn test_expired_turn_returns_budget_without_consuming_next_grant() {
	mut q := &SendQueue{}
	assert q.enter(1)
	assert !q.enter_with_timeout(pending_byte_limit, 10 * time.millisecond)
	wait_for_backlog(q, 0, 0)
	next := spawn q.enter(pending_byte_limit)
	wait_for_backlog(q, 1, pending_byte_limit)
	q.leave()
	assert next.wait()
	q.leave()
	assert !q.active
}
