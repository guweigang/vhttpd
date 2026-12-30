module executor

import sync
import config as app_config
import state_store
import application_logs
import app_variables

pub struct VjsxRuntimeFacadeConfig {
pub:
	variables app_variables.Store
	app_entry                  string
	module_root                string
	build_root                 string
	signature_root             string
	signature_include          []string
	signature_exclude          []string
	runtime_profile            string
	thread_count               int
	execution_timeout_ms       int
	promise_timeout_ms         int
	memory_limit_mb            int
	max_requests               int
	enable_fs                  bool
	enable_process             bool
	enable_network             bool
	enable_item_render_streams bool = true
	websocket_affinity         app_config.WebSocketAffinityConfig
	websocket_actor            app_config.WebSocketActorConfig
}

// Each executor owns its configuration containers; snapshots own separate
// containers too. Strings and actor-source scalar fields are immutable values.
fn (config VjsxRuntimeFacadeConfig) owned_copy() VjsxRuntimeFacadeConfig {
	return VjsxRuntimeFacadeConfig{
		...config
		signature_include: config.signature_include.clone()
		signature_exclude: config.signature_exclude.clone()
		websocket_actor:   app_config.WebSocketActorConfig{
			...config.websocket_actor
			sources: config.websocket_actor.sources.clone()
			events:  config.websocket_actor.events.clone()
		}
	}
}

pub struct VjsxRuntimeFacade {
pub mut:
	config       VjsxRuntimeFacadeConfig
	bootstrapped bool
	last_error   string
}

pub struct VjsxExecutionLane {
pub:
	id string
pub mut:
	served_requests i64
	healthy         bool = true
	dirty           bool
	inflight        int
	last_error      string
}

pub struct VjsxExecutorState {
pub mut:
	mcp_signals &McpSignals = &McpSignals{}
	mu sync.Mutex
mut:
	egress_cache &LiveEgress = &LiveEgress{}
	application_log_scope application_logs.Scope
	http_waiting                            int
	http_queue_waits                        i64
	http_queue_timeouts                     i64
	http_last_queue_timeout                 i64
	tasks                                   map[u64]&ExecutorTaskControl
	active_task_by_lane                     map[string]&ExecutorTaskControl
	stopping                                bool
	closed                                  bool
	mailbox_schedulers                      int
	host_builders                           int
	signature_refresh_thread                thread
	builtin_entry ?&VjsxBuildDirectory
	tls_manage ?fn (TlsManagementRequest) !string
	app_ref                                 ?EmbeddedHost
	facade                                  VjsxRuntimeFacade
	session_store                           state_store.MemoryStateStore[string]
	lane_health                             []VjsxLaneHealth
	lanes                                   []VjsxExecutionLane
	hosts                                   []VjsxLaneHost
	lane_workers                            []VjsxLaneWorker
	rr_index                                int
	lane_avail_ch                           chan bool
	websocket_affinity_lane_by_key          map[string]string
	websocket_affinity_ref_count_by_key     map[string]int
	websocket_connection_lane_by_id         map[string]string
	websocket_connection_affinity_key_by_id map[string]string
	websocket_connection_actor_key_by_id    map[string]string
	websocket_connection_actor_class_by_id  map[string]string
	websocket_mailbox_by_key                map[string][]InProcVjsxWebSocketTask
	websocket_mailbox_pending_keys          []string
	websocket_mailbox_running_by_key        map[string]u64 // selected task control identity
	lane_wakeup_workers                     int
	lane_wakeup_dispatchers                 int
	lane_wakeup_owners                      map[string]&VjsxLaneWakeupOwner
	lane_wakeup_by_id                       map[string]&VjsxLaneWakeup
	cached_source_probe                     string
	cached_source_signature                 string
	signature_refresh_started               bool
	signature_refresh_stop                  bool
	signature_last_checked_at               i64
	signature_last_probe_at                 i64
	signature_pending_since                 i64
	signature_last_error                    string
	warmup_source_signature                 string
	warmup_running                          bool
	warmup_completed                        bool
	warmup_last_error                       string
	app_startup_source_signature            string
	job_schedule                            ?&VjsxJobSchedule
	// A scheduled context shares engine services, never a foreground JS heap.
	job_lane_id                             string
	job_commit                              bool
	job_active                              bool
	running_jobs                            map[string]bool
	app_startup_running                     bool
	app_startup_completed                   bool
	app_startup_last_error                  string
}

pub struct InProcVjsxExecutor {
pub:
	provider_name string = 'vjsx'
	kind_name     string = 'vjsx'
pub mut:
	state &VjsxExecutorState @[required]
}
