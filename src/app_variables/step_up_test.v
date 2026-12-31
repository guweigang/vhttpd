module app_variables

import crypto.sha256

fn test_recent_session_boundaries() ! {
	mut state := ManagedState{}
	state.add_login('original', 100)
	state.logins << Login{ paired: true, digest: sha256.hexhash('paired'), expires: 800 }
	assert state.logins[0].recent_until() == 400
	assert state.logins[1].recent_until() == 0
	state.verify_session('Bearer paired', 400)!
	assert state.logins[1].recent_until() == 700
	assert state.logins[0].recent_until() == 400
	state.verify_session('Bearer paired', 750)!
	assert state.logins[1].recent_until() == 800
	assert state.logins[1].paired && state.logins.len == 2
	if _ := state.verify_session('Bearer paired', 800) {
		assert false
	}
}
