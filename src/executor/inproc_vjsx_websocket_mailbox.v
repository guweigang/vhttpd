module executor

import json2 as json
import time

const websocket_mailbox_task_limit = 1024
const websocket_mailbox_key_limit = 128
const websocket_mailbox_byte_limit = 16 * 1024 * 1024
const websocket_mailbox_frame_limit = 1024 * 1024

fn (e InProcVjsxExecutor) bind_websocket_task_lane(task InProcVjsxWebSocketTask, lane_id string) {
	if lane_id.trim_space() == '' {
		return
	}
	if task.actor_serialized {
		return
	}
	key := task.affinity_key.trim_space()
	if !WebSocketAffinityPolicy.should_pin_lane(task.frame, key) {
		return
	}
	if key == '' && task.frame.id.trim_space() == '' {
		return
	}
	mut state := e.state
	state.mu.@lock()
	defer {
		state.mu.unlock()
	}
	if state.stopping { return }
	if (state.websocket_mailbox_running_by_key[key] or { u64(0) }) != task_control_id(task.slot.control)
		|| !task_is_pending(task.slot.control) {
		return
	}
	existing_key := state.websocket_connection_affinity_key_by_id[task.frame.id] or { '' }
	// A queued frame can predate an explicit affinity migration. Binding its
	// lane must not move the connection back or recreate the old reference.
	if existing_key != '' && existing_key != key { return }
	if key != '' {
		state.websocket_affinity_lane_by_key[key] = lane_id
	}
	if task.frame.id.trim_space() != '' {
		state.websocket_connection_lane_by_id[task.frame.id] = lane_id
		if key != '' {
			if existing_key == '' {
				state.websocket_affinity_ref_count_by_key[key] = (state.websocket_affinity_ref_count_by_key[key] or { 0 }) + 1
			}
			state.websocket_connection_affinity_key_by_id[task.frame.id] = key
		}
	}
}

struct WebSocketMailboxSelection {
	key  string                  @[required]
	task InProcVjsxWebSocketTask @[required]
}

// Pop one queue head and mark its mailbox running under the same lock.
fn (mut state VjsxExecutorState) take_websocket_mailbox_task() ?WebSocketMailboxSelection {
	mut selected_key := ''
	mut selected_task_handle := ?InProcVjsxWebSocketTask(none)
	mut selected_priority := -1000000000
	state.mu.@lock()
	if state.stopping || state.websocket_mailbox_pending_keys.len == 0 {
		state.mu.unlock()
		return none
	}
	mut filtered_pending_keys := []string{}
	for key in state.websocket_mailbox_pending_keys {
		if key in state.websocket_mailbox_running_by_key {
			if key !in filtered_pending_keys {
				filtered_pending_keys << key
			}
			continue
		}
		queue := state.websocket_mailbox_by_key[key] or { []InProcVjsxWebSocketTask{} }
		if queue.len == 0 {
			continue
		}
		if key !in filtered_pending_keys {
			filtered_pending_keys << key
		}
		priority := if queue[0].actor_serialized {
			queue[0].actor_priority
		} else {
			queue[0].affinity_priority
		}
		if selected_key == '' || priority > selected_priority {
			selected_key = key
			selected_task_handle = queue[0]
			selected_priority = priority
		}
	}
	state.websocket_mailbox_pending_keys = filtered_pending_keys
	if selected_key != '' {
		queue := state.websocket_mailbox_by_key[selected_key] or { []InProcVjsxWebSocketTask{} }
		remaining := if queue.len > 1 { queue[1..] } else { []InProcVjsxWebSocketTask{} }
		if remaining.len == 0 {
			state.websocket_mailbox_by_key.delete(selected_key)
			mut next_pending_keys := []string{}
			for key in state.websocket_mailbox_pending_keys {
				if key != selected_key {
					next_pending_keys << key
				}
			}
			state.websocket_mailbox_pending_keys = next_pending_keys
		} else {
			state.websocket_mailbox_by_key[selected_key] = remaining
		}
		if selected := selected_task_handle {
			state.websocket_mailbox_running_by_key[selected_key] = task_control_id(selected.slot.control)
		}
	}
	state.mu.unlock()
	task := selected_task_handle or { return none }
	return WebSocketMailboxSelection{ key: selected_key, task: task }
}

fn (e InProcVjsxExecutor) try_schedule_websocket_mailboxes() {
	mut scheduling_state := e.state
	scheduling_state.mu.@lock()
	if scheduling_state.stopping {
		scheduling_state.mu.unlock()
		return
	}
	scheduling_state.mailbox_schedulers++
	scheduling_state.mu.unlock()
	defer {
		scheduling_state.mu.@lock()
		scheduling_state.mailbox_schedulers--
		scheduling_state.mu.unlock()
	}
	for {
		mut state := e.state
		selection := state.take_websocket_mailbox_task() or { return }
		selected_key := selection.key
		selected_task := selection.task
		if selected_task.frame.event == 'open' {
		}
		mut preferred_lane_id := ''
		mut state_lane := e.state
		state_lane.mu.@lock()
		if !selected_task.actor_serialized {
			preferred_lane_id = state_lane.websocket_affinity_lane_by_key[selected_key] or { '' }
		}
		state_lane.mu.unlock()
		lane := if preferred_lane_id != '' {
			e.acquire_lane_by_id(preferred_lane_id, 0) or {
				if err.msg() == 'inproc_vjsx_executor_lane_backoff' {
					e.reject_websocket_task(selected_task, err.msg())
					continue
				}
				e.restore_websocket_mailbox_task(selected_key, selected_task)
				return
			}
		} else {
			e.acquire_next_lane(0) or {
				if err.msg() == 'inproc_vjsx_executor_lane_backoff' {
					e.reject_websocket_task(selected_task, err.msg())
					continue
				}
				e.restore_websocket_mailbox_task(selected_key, selected_task)
				return
			}
		}
		selected_lane_id := lane.id
		e.bind_websocket_task_lane(selected_task, selected_lane_id)
		e.dispatch_websocket_task_to_lane(selected_task, selected_lane_id) or {
			e.release_lane(selected_lane_id)
			e.restore_websocket_mailbox_task(selected_key, selected_task)
			return
		}
	}
}

fn (e InProcVjsxExecutor) enqueue_websocket_mailbox_task(task InProcVjsxWebSocketTask) {
	bytes := json.encode(task.frame).len
	if bytes > websocket_mailbox_frame_limit {
		e.reject_websocket_task(task, 'inproc_vjsx_executor_mailbox_capacity')
		return
	}
	key := if task.actor_serialized {
		task.actor_key.trim_space()
	} else {
		task.affinity_key.trim_space()
	}
	if key == '' {
		e.reject_websocket_task(task, 'inproc_vjsx_executor_mailbox_key_missing')
		return
	}
	if key.len > 4096 {
		e.reject_websocket_task(task, 'inproc_vjsx_executor_mailbox_capacity')
		return
	}
	mut state := e.state
	state.mu.@lock()
	if state.stopping {
		state.mu.unlock()
		e.cancel_websocket_task(task)
		return
	}
	mut count := 0
	mut key_count := 0
	mut retained_bytes := bytes
	for _, existing in state.tasks {
		existing.mu.@lock()
		if existing.mailbox_key != '' {
			count++
			retained_bytes += existing.mailbox_bytes
			if existing.mailbox_key == key { key_count++ }
		}
		existing.mu.unlock()
	}
	if count >= websocket_mailbox_task_limit || key_count >= websocket_mailbox_key_limit
		|| retained_bytes > websocket_mailbox_byte_limit {
		state.mu.unlock()
		e.reject_websocket_task(task, 'inproc_vjsx_executor_mailbox_capacity')
		return
	}
	mut control := task.slot.control
	state.register_task_locked(mut control, '', false, task.done) or {
		state.mu.unlock()
		return
	}
	control.mu.@lock()
	control.started = task.started
	control.mailbox_key = key
	control.mailbox_bytes = bytes
	control.mailbox_deadline = time.sys_mono_now() + inproc_vjsx_websocket_queue_wait_timeout
	control.mu.unlock()
	mut queue := state.websocket_mailbox_by_key[key] or { []InProcVjsxWebSocketTask{} }
	queue << task
	state.websocket_mailbox_by_key[key] = queue
	if key !in state.websocket_mailbox_pending_keys {
		state.websocket_mailbox_pending_keys << key
	}
	state.mu.unlock()
	e.try_schedule_websocket_mailboxes()
}

// Caller holds state.mu. A retired task cannot release a later selection of
// the same mailbox key, including after affinity withdrawal and reuse.
fn (mut state VjsxExecutorState) release_websocket_mailbox_claim_locked(key string, control &ExecutorTaskControl) bool {
	if (state.websocket_mailbox_running_by_key[key] or { u64(0) }) != task_control_id(control) {
		return false
	}
	state.websocket_mailbox_running_by_key.delete(key)
	return true
}

fn (e InProcVjsxExecutor) restore_websocket_mailbox_task(key string, task InProcVjsxWebSocketTask) {
	mut state := e.state
	state.mu.@lock()
	if state.stopping {
		state.mu.unlock()
		e.cancel_websocket_task(task)
		return
	}
	if !state.release_websocket_mailbox_claim_locked(key, task.slot.control) {
		state.mu.unlock()
		mut control := task.slot.control
		e.cancel_task(mut control, 'inproc_vjsx_executor_mailbox_retired')
		return
	}
	task.slot.control.mu.@lock()
	cancelled := task.slot.control.reason != ''
	task.slot.control.mu.unlock()
	if cancelled {
		state.mu.unlock()
		return
	}
	queue := state.websocket_mailbox_by_key[key] or { []InProcVjsxWebSocketTask{} }
	mut restored := [task]
	restored << queue
	state.websocket_mailbox_by_key[key] = restored
	if key !in state.websocket_mailbox_pending_keys { state.websocket_mailbox_pending_keys << key }
	state.mu.unlock()
}

fn (e InProcVjsxExecutor) cancel_websocket_task(original InProcVjsxWebSocketTask) {
	e.reject_websocket_task(original, 'inproc_vjsx_executor_closed')
}

fn (e InProcVjsxExecutor) reject_websocket_task(original InProcVjsxWebSocketTask, reason string) {
	mut task := original
	task.slot.mu.@lock()
	task.slot.result = InProcVjsxWebSocketTaskResult{ error: reason }
	task.slot.ready = true
	task.slot.mu.unlock()
	// Also bind tasks rejected before admission; cancellation has one notifier.
	task.slot.control.mu.@lock()
	task.slot.control.done = task.done
	task.slot.control.started = task.started
	task.slot.control.mu.unlock()
	e.cancel_task(mut task.slot.control, reason)
}
