module protocol

import json2

pub fn (mut s McpState) watch(id string, w ResourceWatch) bool {
	s.mu.@lock()
	defer { s.mu.unlock() }
	mut session := s.sessions[id] or { return false }
	if w.uri.len == 0 || w.uri.len > 512 { return false }
	if w.key == '' {
		session.watches.delete(w.uri)
	} else {
		if w.uri !in session.watches && session.watches.len >= 32 { return false }
		session.watches[w.uri] = w
	}
	s.sessions[id] = session
	return true
}

pub fn (mut s McpState) refresh_resources(id string, version fn (string) string) {
	s.mu.@lock()
	defer { s.mu.unlock() }
	mut session := s.sessions[id] or { return }
	for uri, w in session.watches {
		if session.pending.len >= 64 { break }
		current := version(w.key)
		if current == w.version { continue }
		session.pending << '{"jsonrpc":"2.0","method":"notifications/resources/updated","params":{"uri":' + json2.encode(uri,
			escape_unicode: true
			time_as_unix:   true
		) + '}}'
		session.watches[uri] = ResourceWatch{ ...w, version: current }
	}
	s.sessions[id] = session
}
