module protocol

fn test_resource_updates_coalesce_and_stay_on_subscribed_session() {
	mut s := McpState{}
	s.sessions['a'] = Session{ id: 'a' }
	s.sessions['b'] = Session{ id: 'b' }
	w := ResourceWatch{ uri: 'agentmail://inbox', key: 'one', version: '0' }
	assert !s.watch('missing', w)
	assert s.watch('a', w)
	assert s.watch('b', ResourceWatch{ ...w, key: 'two' })
	for id in ['a', 'a', 'b'] {
		s.refresh_resources(id, fn (key string) string {
			return if key == 'one' { '2' } else { '0' }
		})
	}
	assert s.sessions['a'].pending == ['{"jsonrpc":"2.0","method":"notifications/resources/updated","params":{"uri":"agentmail://inbox"}}']
	assert s.sessions['b'].pending.len == 0
	assert s.watch('a', ResourceWatch{ uri: w.uri })
	s.refresh_resources('a', fn (_ string) string { return '3' })
	assert s.sessions['a'].pending.len == 1
	for i in 0 .. 32 {
		assert s.watch('a', ResourceWatch{ ...w, uri: 'x://${i}' })
	}
	assert !s.watch('a', w)
}
