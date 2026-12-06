module app_meta

fn test_open_app_id_is_a_public_identifier() {
	assert parse_open_app_id('{"open_app_id":"wx-example"}') or { panic(err) } == 'wx-example'
	for invalid in ['{}', '{"open_app_id":7}', '{"open_app_id":" "}',
		'{"open_app_id":"wx-example","secret":"unexpected"}'] {
		if _ := parse_open_app_id(invalid) {
			assert false, 'unexpected takeover context accepted'
		}
	}
}
