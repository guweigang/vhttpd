module host

import app_bundle

fn test_takeover_target_filter_requires_both_identity_and_local_engine_scope() {
	application := RuntimeApplication{ id: 'alpha', identity: app_bundle.ApplicationIdentity{ app_id: 'app-a' }, engines: [ApplicationItem{ id: 'local-a', kind: 'vjsx' }] }
	targets := [
		TakeoverApplicationTarget{ binding: ApplicationBinding{ app_id: 'app-a', installation_id: 'remote-a' }, local_engine: 'local-a' },
		TakeoverApplicationTarget{ binding: ApplicationBinding{ app_id: 'app-b', installation_id: 'remote-b' }, local_engine: 'local-b' },
		TakeoverApplicationTarget{ binding: ApplicationBinding{ app_id: 'app-a', installation_id: 'other-local-copy' }, local_engine: 'local-copy' },
		TakeoverApplicationTarget{ binding: ApplicationBinding{ app_id: 'app-a', installation_id: 'remote-a-second' }, local_engine: 'local-a' },
	]
	selected := takeover_targets_for_application(targets, application)
	assert selected.map(it.binding.installation_id) == ['remote-a', 'remote-a-second']
	assert takeover_targets_for_application(targets, RuntimeApplication{ ...application, identity_error: 'ambiguous' }).len == 0
	assert takeover_targets_for_application(targets, RuntimeApplication{ ...application, identity: app_bundle.ApplicationIdentity{} }).len == 0
	// Name matching never admits another application's installation.
	assert takeover_targets_for_application(targets, RuntimeApplication{ ...application, id: 'app-b' }).len == 2
}

fn test_takeover_stop_of_another_application_is_rejected_before_http_request() {
	mut manager := new_manager()
	manager.phase = .running
	manager.token = 'fixture'
	manager.takeover_status = TakeoverStatus{ known: true, active: true, application_id: 'app-a', installation_id: 'install-a', lease_id: 'lease-a' }
	manager.takeover_selection = TakeoverSelection{ relay_id: 'edge' }
	manager.control_takeover('stop', TakeoverSelection{ relay_id: 'edge', application_id: 'app-b', installation_id: 'install-b' }) or {
		assert err.msg().contains('不属于所选应用')
		return
	}
	assert false, 'Foreign application stop was accepted'
}
