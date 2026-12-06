module app_meta

import json2 as json
import os

// The optional public takeover defaults travel with the application. Keeping
// them separate lets older runtimes continue to parse the application manifest.
pub fn read_open_app_id(root string) !string {
	path := os.join_path(root, 'takeover.json')
	if os.is_link(root) || os.is_link(path) { return error('invalid_takeover_context') }
	if !os.exists(path) { return '' }
	if !os.is_file(path) || os.file_size(path) > 1024 { return error('invalid_takeover_context') }
	return parse_open_app_id(os.read_file(path)!)
}

pub fn parse_open_app_id(text string) !string {
	if text.len > 1024 { return error('invalid_takeover_context') }
	fields := json.decode[map[string]json.Any](text) or {
		return error('invalid_takeover_context')
	}
	value := fields['open_app_id'] or { return error('invalid_takeover_context') }
	if fields.len != 1 || value !is string { return error('invalid_takeover_context') }
	id := value.str()
	if id == '' || id != id.trim_space() || id.len > 128 || id.bytes().any(it < 32 || it == 127) {
		return error('invalid_takeover_context')
	}
	return id
}
