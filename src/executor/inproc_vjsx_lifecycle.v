module executor

import time
import os
import state_store

pub fn (e InProcVjsxExecutor) remember_app(mut app EmbeddedHost) {
	mut state := e.state
	state.mu.@lock()
	if !state.stopping { state.app_ref = app }
	state.mu.unlock()
}

pub fn new_inproc_vjsx_executor(input VjsxRuntimeFacadeConfig) InProcVjsxExecutor {
	config := input.owned_copy()
	mut lanes := []VjsxExecutionLane{}
	if config.thread_count > 0 {
		for i in 0 .. config.thread_count {
			lanes << VjsxExecutionLane{
				id: 'lane_${i}'
			}
		}
	}
	mut job_lane_id := ''
	entry := config.variables.policy('vjsx_job_entry')
	if lanes.len > 0 && entry != '' && entry == os.file_name(config.app_entry) {
		job_lane_id = 'scheduled'
		lanes << VjsxExecutionLane{id: job_lane_id}
	}
	mut hosts := []VjsxLaneHost{}
	for _ in 0 .. lanes.len {
		hosts << VjsxLaneHost.empty()
	}
	mut lane_workers := []VjsxLaneWorker{}
	for lane in lanes {
		lane_workers << VjsxLaneWorker{
			lane_id:         lane.id
			websocket_tasks: chan InProcVjsxWebSocketTask{cap: 64}
			snapshot_tasks:  chan InProcVjsxLaneSnapshotTask{cap: 16}
			warmup_tasks:    chan InProcVjsxLaneWarmupTask{cap: 4}
			pump_tasks:      chan InProcVjsxLanePumpTask{cap: 4}
			affinity_tasks:  chan InProcVjsxLaneAffinityTask{cap: 16}
			stop_ch:         chan bool{cap: 1}
		}
	}
	initial_probe := if config.app_entry.trim_space() != '' {
		config.source_probe()
	} else {
		''
	}
	mut routes := &LiveEgress{}
	routes.refresh(config.variables)
	initial_signature := if config.app_entry.trim_space() != '' {
		routes.signature(config.source_signature())
	} else {
		''
	}
	now_ms := time.now().unix_milli()
	mut runner := InProcVjsxExecutor{
		state: &VjsxExecutorState{
			job_lane_id: job_lane_id
			egress_cache: routes
			facade:                                  VjsxRuntimeFacade{
				config: config
			}
			session_store:                           state_store.MemoryStateStore.new[string]()
			lane_health: []VjsxLaneHealth{len: lanes.len}
			lanes:                                   lanes
			lane_avail_ch:                           chan bool{cap: 1024}
			hosts:                                   hosts
			lane_workers:                            lane_workers
			websocket_affinity_lane_by_key:          map[string]string{}
			websocket_affinity_ref_count_by_key:     map[string]int{}
			websocket_connection_lane_by_id:         map[string]string{}
			websocket_connection_affinity_key_by_id: map[string]string{}
			websocket_connection_actor_key_by_id:    map[string]string{}
			websocket_connection_actor_class_by_id:  map[string]string{}
			websocket_mailbox_by_key:                map[string][]InProcVjsxWebSocketTask{}
			websocket_mailbox_pending_keys:          []string{}
			websocket_mailbox_running_by_key:        map[string]u64{}
			lane_wakeup_by_id:                       map[string]&VjsxLaneWakeup{}
			cached_source_probe:                     initial_probe
			cached_source_signature:                 initial_signature
			signature_last_checked_at:               if initial_signature != '' {
				now_ms
			} else {
				0
			}
			signature_last_probe_at:                 if initial_probe != '' {
				now_ms
			} else {
				0
			}
		}
	}
	runner.start_lane_workers()
	return runner
}

pub fn (e InProcVjsxExecutor) kind() string {
	return e.kind_name
}

pub fn (e InProcVjsxExecutor) model() LogicExecutorModel {
	_ = e
	return .embedded
}

pub fn (e InProcVjsxExecutor) provider() string {
	return e.provider_name
}

pub fn (e InProcVjsxExecutor) admin_details() LogicExecutorAdminDetails {
	config := e.facade_snapshot().config
	return LogicExecutorAdminDetails{
		kind:            e.kind()
		provider:        e.provider()
		model:           LogicExecutorModel.embedded.str()
		runtime_profile: config.runtime_profile
		lane_count:      config.thread_count
		module_root:     config.module_root
		build_root:      config.build_root
		signature_root:  config.signature_root
		max_requests:    config.max_requests
		enable_fs:       config.enable_fs
		enable_process:  config.enable_process
		enable_network:  config.enable_network
	}
}

pub fn (e InProcVjsxExecutor) lane_count() int {
	mut state := e.state
	state.mu.@lock()
	defer {
		state.mu.unlock()
	}
	return state.lanes.len
}

pub fn (e InProcVjsxExecutor) facade_snapshot() VjsxRuntimeFacade {
	mut state := e.state
	state.mu.@lock()
	defer {
		state.mu.unlock()
	}
	return VjsxRuntimeFacade{ ...state.facade, config: state.facade.config.owned_copy() }
}

pub fn (e InProcVjsxExecutor) lane_snapshot() []VjsxExecutionLane {
	mut state := e.state
	state.mu.@lock()
	defer {
		state.mu.unlock()
	}
	return state.lanes.clone()
}
