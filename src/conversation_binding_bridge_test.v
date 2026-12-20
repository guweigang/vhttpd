module main

import conversation_binding
import executor
import feishu
import worker

fn test_default_bridge_and_worker_callbacks_keep_distinct_signatures() {
	bridge := FeishuCardBridgeContext{ state: &feishu.FeishuState{} }
	bridge.release_binding(conversation_binding.Release{ platform: 'feishu' })
	connector := worker.ConnectorContext{}
	if _ := connector.select_socket() {
		assert false
	} else {
		assert err.msg() == 'worker_request_host_missing'
	}
	connector.emit('test', map[string]string{})
	connector.release('test')
	dispatch_ctx := worker.DispatchContext{}
	if _ := dispatch_ctx.open() {
		assert false
	} else {
		assert err.msg() == 'worker_request_host_missing'
	}
	dispatch_ctx.finished('test')
	mut lease := &executor.WorkerRequestLease{ socket_path: 'test' }
	lease.finish()
}

fn test_bridge_release_can_use_a_non_codex_coordinator() {
	mut state := &feishu.FeishuState{}
	mut authority := feishu.new_bridge_authority()
	mut releases := &[]conversation_binding.Release{}
	mut bridge := FeishuCardBridgeContext{
		state: state
		release_binding: fn [mut releases] (release conversation_binding.Release) {
			releases << release
		}
	}
	state.mu.@lock()
	state.register_stream_buffer_unlocked('message', 'stream', 'main', '', '', '')
	state.mu.unlock()
	bridge.retire_authority(mut authority)
	assert releases.len == 0
	assert state.buffer_snapshot('message') != none
	bridge.release_binding(feishu.WireStreamRelease{
		stream_id: 'stream'
		generation: 'generation'
		message_ids: ['message']
		retire_route: true
	}.binding_release())
	assert releases.len == 1
	assert (*releases)[0].platform == 'feishu'
	assert (*releases)[0].generation == 'generation'
	assert (*releases)[0].retire_route
}
