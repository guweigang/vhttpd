module main

import app_variables
import json2 as json
import os

fn workbench_application_variables(config_path string, engine_id string) !string {
	raw := os.get_raw_line()
	if raw.len > 15000 { return error('application_variables_invalid_change') }
	request := json.decode[app_variables.Request](raw)!
	if request.change.action == 'copy' {
		value := app_variables.copy_for_engine(config_path, engine_id, request)!
		return json.encode(app_variables.CopyResponse{value: value}, escape_unicode: true)
	}
	result := app_variables.apply_for_engine(config_path, engine_id, request)!
	return if request.include_import_status {
		json.encode(result, escape_unicode: true)
	} else {
		json.encode(result.entries, escape_unicode: true)
	}
}
