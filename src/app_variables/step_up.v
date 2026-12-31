module app_variables

import crypto.sha256

// A recent authentication belongs to one live session, never to the account.
// Derive the original window for sessions persisted before verified_until.
fn (login Login) recent_until() i64 {
	if login.verified_until > 0 {
		return login.verified_until
	}
	if login.paired {
		return 0
	}
	return login.expires - 28800 + 300
}

fn (mut a ManagedState) verify_session(auth string, now i64) ! {
	if !auth.starts_with('Bearer ') {
		return error('unauthorized')
	}
	current := sha256.hexhash(auth[7..])
	for i, login in a.logins {
		if login.digest == current && login.expires > now {
			a.logins[i] = Login{
				...login
				verified_until: if login.expires < now + 300 { login.expires } else { now + 300 }
			}
			return
		}
	}
	return error('unauthorized')
}
