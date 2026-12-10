module host

import app_variables
import json2 as json
import os

pub type ApplicationVariableRequest = app_variables.Request

pub struct ApplicationVariableResult {
pub:
	sequence u64
	view     app_variables.View
	error    string
}

pub struct ApplicationVariableCopyResult {
pub:
	value    string
	error    string
}

pub fn edit_application_variables(config_path string, engine_id string, request ApplicationVariableRequest) !app_variables.View {
	return app_variables.apply_for_engine(config_path, engine_id, request)
}

fn (mut s ServerSession) edit_remote_application_variables(command ServerCommand) !app_variables.View {
	result := s.remote_application_variable_request(command)!
	if result.trim_space().starts_with('[') {
		return app_variables.View{ entries: json.decode[[]app_variables.Entry](result)! }
	}
	view := json.decode[app_variables.View](result) or { return error('远端运行包未返回有效的变量列表。') }
	// Older runtimes advertised the same environment file for every app.
	return app_variables.View{ ...view, can_import_credentials: view.scoped_credentials && view.can_import_credentials }
}

fn (mut s ServerSession) copy_remote_application_variable(command ServerCommand) !string {
	result := s.remote_application_variable_request(command) or {
		return error('复制远端变量失败，请检查 SSH 连接、变量状态和远端运行包版本。')
	}
	response := json.decode[app_variables.CopyResponse](result) or {
		return error('远端运行包不支持复制变量，请更新运行包。')
	}
	return response.value or { error('远端运行包不支持复制变量，请更新运行包。') }
}

fn (mut s ServerSession) remote_application_variable_request(command ServerCommand) !string {
	if s.server.id != command.server.id {
		return error('目标主机已变化，请重新选择。')
	}
	// Another Workbench or a remote helper can switch the runtime during this SSH session.
	s.inspect()!
	projects := s.state.projects.filter(it.id == command.project_id)
	if projects.len != 1 { return error('未找到目标运行环境。') }
	profile := projects[0]
	if profile.config_path != os.join_path(s.state.root, 'instances', profile.name, 'vhttpd.toml') {
		return error('当前仅支持工作台管理的 SSH 实例。')
	}
	if s.state.deployments.any(!it.finished()) || s.state.upgrades.any(!it.finished()) {
		return error('请等待远端部署或升级完成。')
	}
	runtime := select_remote_runtime(s.state.runtimes, profile.runtime_id)!
	// Pipe the change over the authenticated SSH channel without putting values in argv.
	request := command.application_variables
	// Older runtimes must refuse mutations instead of writing to a bound credentials file.
	change := if request.change.action in ['set', 'delete'] {
		app_variables.Change{ ...request.change, action: 'managed_' + request.change.action }
	} else {
		request.change
	}
	input := json.encode(app_variables.Request{ ...request, change: change }, escape_unicode: true)
	script := 'set -eu\n' + shell_quote(runtime.path + '/vhttpd') + ' --workbench-application-variables ' +
		shell_quote(profile.config_path) + ' ' + shell_quote(command.name) +
		" <<'VHTTPD_VARIABLE_REQUEST'\n" + input + '\nVHTTPD_VARIABLE_REQUEST\n'
	return s.shell_limited(script, 8000, 2097152) or {
		if request.change.action == 'set_with_secret' {
			return error('远端变量类型切换失败，请更新运行包或刷新变量后重试。')
		}
		return error('远端变量操作失败，请确认目标运行包支持应用变量，并检查应用安装状态。')
	}
}
