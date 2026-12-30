module executor

import time

fn wait_after_maintenance(e InProcVjsxExecutor) i64 {
	start := time.ticks()
	lane := e.acquire_next_lane_tracked(4200, true) or { return -1 }
	e.release_lane(lane.id)
	return time.ticks() - start
}

fn test_lane_release_wakes_waiter_after_task_finish_or_cancel() ! {
	for pending in [false, true] {
		mut state := &VjsxExecutorState{
			lanes:         [VjsxExecutionLane{ id: 'http' }]
			lane_avail_ch: chan bool{cap: 1024}
		}
		e := InProcVjsxExecutor{ state: state }
		mut control := &ExecutorTaskControl{}
		if pending {
			_ := e.select_next_lane()!
		}
		state.register_task_locked(mut control, 'http', pending, chan bool{cap: 1})!
		if !pending {
			assert e.begin_task(mut control, 'http')
		}
		waiter := spawn wait_after_maintenance(e)
		deadline := time.ticks() + 1000
		for e.http_load_snapshot().waiting == 0 && time.ticks() < deadline {
			time.sleep(time.millisecond)
		}
		assert e.http_load_snapshot().waiting == 1
		time.sleep(20 * time.millisecond)
		if pending {
			assert e.cancel_task(mut control, 'test')
		} else {
			e.finish_task(mut control)
		}
		elapsed := waiter.wait()
		assert elapsed >= 0 && elapsed < 1000, 'waited ${elapsed}ms after task pending=${pending}'
		assert e.http_load_snapshot().waiting == 0
	}
}
