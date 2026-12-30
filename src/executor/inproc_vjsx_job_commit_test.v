module executor

fn test_scheduled_lane_admission_and_foreground_priority() ! {
	mut s := &VjsxExecutorState{
		lanes:       [VjsxExecutionLane{ id: 'http' }, VjsxExecutionLane{ id: 'scheduled' }]
		hosts:       [VjsxLaneHost.empty(), VjsxLaneHost.empty()]
		lane_health: []VjsxLaneHealth{len: 2}
		job_lane_id: 'scheduled'
	}
	e := InProcVjsxExecutor{ state: s }
	if _ := s.job_commit_transition(1, 'try') {
		assert false
	}
	http := e.select_next_lane()!
	assert http.id == 'http'
	if _ := e.select_next_lane() {
		assert false
	}
	job := e.select_lane_by_id('scheduled')!
	s.job_active = true
	load := e.http_load_snapshot()
	assert load.capacity == 1 && load.occupied == 1 && load.usable == 1
	assert load.vjsx_lanes.len == 2
	if _ := s.job_commit_transition(0, 'try') {
		assert false
	}
	assert !s.job_commit_transition(1, 'try')!
	e.release_lane(http.id)
	s.http_waiting = 1
	assert !s.job_commit_transition(1, 'try')!
	s.http_waiting = 0
	assert s.job_commit_transition(1, 'try')!
	if _ := e.select_next_lane() {
		assert false
	}
	assert s.job_commit_transition(1, 'leave')!
	assert e.select_next_lane()!.id == 'http'
	e.release_lane(http.id)
	s.cached_source_signature = 'new'
	if _ := s.job_commit_transition(1, 'try') {
		assert false
	}
	e.release_lane(job.id)
}
