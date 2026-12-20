module ws

import sync
import time

// A sender keeps its own payload alive and waits for its FIFO turn. This
// preserves synchronous write errors without a dedicated thread per client.
@[heap]
struct WriteTurn {
	bytes int
	ready chan bool = chan bool{cap: 1}
}

@[heap]
struct SendQueue {
mut:
	mu      sync.Mutex
	target  ?&WriteTarget
	active  bool
	closed  bool
	waiting []&WriteTurn
	bytes   int
}

fn (mut q SendQueue) enter(size int) bool {
	return q.enter_with_timeout(size, 5 * time.second)
}

fn (mut q SendQueue) enter_with_timeout(size int, timeout time.Duration) bool {
	q.mu.@lock()
	if q.closed {
		q.mu.unlock()
		return false
	}
	// Only backlog is charged. A single large, uncontended frame retains
	// the existing transport limits and never enters the waiting queue.
	if !q.active {
		q.active = true
		q.mu.unlock()
		return true
	}
	if q.waiting.len >= pending_message_limit || size > pending_byte_limit - q.bytes {
		q.mu.unlock()
		return false
	}
	turn := &WriteTurn{ bytes: size }
	q.bytes += size
	q.waiting << turn
	q.mu.unlock()
	select {
		granted := <-turn.ready {
			return granted
		}
		timeout {
		}
	}
	// The writer or close may have removed the ticket as the timer fired.
	// Consume that decision in this case so a granted turn is never lost.
	q.mu.@lock()
	for i, waiting in q.waiting {
		if voidptr(waiting) == voidptr(turn) {
			q.waiting.delete(i)
			q.bytes -= size
			q.mu.unlock()
			return false
		}
	}
	q.mu.unlock()
	return <-turn.ready
}

fn (mut q SendQueue) leave() {
	q.mu.@lock()
	defer { q.mu.unlock() }
	if q.waiting.len == 0 {
		q.active = false
		return
	}
	next := q.waiting[0]
	q.waiting.delete(0)
	q.bytes -= next.bytes
	next.ready <- true
}

// Never wait for network I/O during close or registration replacement.
fn (mut q SendQueue) cancel() {
	q.mu.@lock()
	defer { q.mu.unlock() }
	q.closed = true
	for turn in q.waiting { turn.ready <- false }
	q.waiting = []
	q.bytes = 0
}

fn (state &DispatchConnState) cancel_writes() {
	mut queue := state.writes
	queue.cancel()
}

// Broadcasts share a bounded helper budget. The calling thread also drains
// work and joins every helper before returning the actual delivery count.
@[heap]
struct BroadcastBatch {
	targets []HubSendTarget
	data    string
	opcode  string
mut:
	mu   sync.Mutex
	next int
}

fn (mut batch BroadcastBatch) deliver(mut hub HubState) int {
	mut delivered := 0
	for {
		batch.mu.@lock()
		idx := batch.next
		batch.next++
		batch.mu.unlock()
		if idx >= batch.targets.len { break }
		target := batch.targets[idx]
		if hub.send_client_expected(target.id, target.client, target.registration, batch.data, batch.opcode) { delivered++ }
	}
	return delivered
}

fn (mut batch BroadcastBatch) assist(mut hub HubState) int {
	defer { _ := <-hub.broadcast_helpers }
	return batch.deliver(mut hub)
}

fn (mut batch BroadcastBatch) run(mut hub HubState) int {
	mut jobs := []thread int{}
	limit := if batch.targets.len > 32 { 4 } else { 1 }
	for jobs.len < limit && jobs.len + 1 < batch.targets.len {
		select {
			hub.broadcast_helpers <- true {
				jobs << spawn batch.assist(mut hub)
			}
			else {
				break
			}
		}
	}
	mut delivered := batch.deliver(mut hub)
	for job in jobs { delivered += job.wait() }
	return delivered
}
