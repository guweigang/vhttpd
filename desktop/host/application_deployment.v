module host

import app_bundle
import app_meta
import app_variables
import crypto.sha256
import encoding.base64
import json2 as json
import os
import runtime_upgrade
import time

pub type ApplicationDeploymentPreview = runtime_upgrade.DeploymentPreview
pub type ApplicationDeploymentStatus = runtime_upgrade.DeploymentStatus

fn (mut s ServerSession) discard_deployment() ! {
	if s.pending_deployment.id == '' { return }
	if s.state.deployments.any(!it.finished()) {
		return error('部署正在远端执行，不能删除恢复文件。')
	}
	path := os.join_path(os.dir(s.pending_deployment.config_path), '.desktop-deployments', s.pending_deployment.id)
	s.shell('set -eu\np=' + shell_quote(path) + '\n[ ! -L "$p" ] && rm -rf -- "$p"\n', 5000)!
	s.pending_deployment = runtime_upgrade.DeploymentRequest{}
	s.deployment_rollback = false
	s.state = ServerSnapshot{ ...s.state, deployment_preview: ApplicationDeploymentPreview{}, mcp_release_preview: McpReleasePreview{} }
}

fn (mut s ServerSession) prepare_application(input ServerCommand) ! {
	mut command := input
	if (command.resolve_target_installation || command.local_project.gateway_change.revision != '') && command.server.id != s.server.id {
		return error('部署目标发生变化，请重新预览。')
	}
	s.inspect()!
	if s.state.upgrades.any(!it.finished()) || s.state.deployments.any(!it.finished()) {
		return error('远端正在升级或部署，请等待操作完成。')
	}
	matches := s.state.projects.filter(it.id == command.project_id)
	if matches.len != 1 { return error('请选择目标服务器上的实例。') }
	p := matches[0]
	if p.config_path != os.join_path(s.state.root, 'instances', p.name, 'vhttpd.toml') || p.runtime_id == '' || (command.runtime_id != '' && p.runtime_id != command.runtime_id) {
		return error('当前仅支持工作台管理的 SSH 手工实例。')
	}
	runtime := select_remote_runtime(s.state.runtimes, p.runtime_id)!
	protocol := s.shell(shell_quote(runtime.path + '/vhttpd') + ' --workbench-deploy-version', 8000) or { return error('目标运行包尚不支持应用部署。请先在运行环境升级到支持应用部署的新版，再重试。') }
	if protocol.trim_space() != '1' {
		return error('远端应用部署协议不兼容，请先升级运行包。')
	}
	if command.component_id != '' {
		version := s.shell(shell_quote(runtime.path + '/vhttpd') + ' --workbench-component-version', 8000) or { return error('请先升级目标运行包，以支持独立应用安装。') }
		if version.trim_space() !in ['1','2','3','4'] { return error('独立应用安装协议不兼容。') }
        if command.adopt_engines.len > 0 && version.trim_space() !in ['3','4'] {return error('旧应用身份迁移需要新版运行包，请先升级运行环境。')}
        if (command.target_installation_id != '' || os.exists(os.join_path(command.local_project.workdir,'app.json'))) && version.trim_space() !in ['2','3','4'] { return error('应用身份与更新部署需要新版运行包，请先升级目标运行环境。') }
		manifest := if command.local_project.gateway_change.revision != '' {app_meta.Manifest{}} else {app_meta.read(command.local_project.workdir) or { app_meta.Manifest{} }}
		if manifest.credentials.len > 0 || manifest.credential_templates.len > 0 {
			capability := s.shell(shell_quote(runtime.path + '/vhttpd') + ' --workbench-credentials-version', 8000) or {
				return error('请升级目标运行包以支持凭据组。')
			}
			if capability.trim_space() != '1' { return error('请升级目标运行包以支持凭据组。') }
		}
		if manifest.variables.len > 0 && version.trim_space() != '4' {
			return error('目标运行包需要升级后才能部署声明了变量的应用。')
		}
	}
	s.discard_deployment()!
	mut manager := &RemoteManager{}
	manager.connect_with_session(p, '', s.state.control_path)!
	defer {
		manager.disconnect()
		for endpoint in manager.browser_endpoints {
			mut server := endpoint.server
			server.stop()
		}
	}
	instance := json.decode[RemoteInstance](manager.request(.get, '/admin/workbench/instance', '')!.body)!
	if !instance.ready || !instance.manual_restart || instance.disk_revision == '' || instance.disk_revision != instance.effective_revision {
		return error('请先让目标实例业务就绪、配置全部生效，再部署应用。')
	}
	if command.resolve_target_installation {
		meta := app_meta.read(command.local_project.workdir)!
		if meta.id != command.deployment_source_app_id { return error('application_binding_mismatch') }
		response := manager.request(.get, '/admin/apps', '')!
		if response.status_code != 200 { return error('无法读取目标运行环境的应用列表。') }
		inventory := json.decode[ApplicationsResponse](response.body)!
		installation_id := target_deployment_installation(inventory.apps, command.component_id, meta.id)!
		command = ServerCommand{...command, target_installation_id: installation_id}
	}
	if command.target_installation_id != '' && command.local_project.gateway_change.revision == '' {
		response := manager.request(.get, '/admin/apps', '')!
		if response.status_code != 200 {return error('无法读取目标运行环境的应用列表。')}
		inventory := json.decode[ApplicationsResponse](response.body)!
		for item in inventory.apps {
			if item.identity.installation_id == command.target_installation_id && item.builtin_entry == 'builtin:acme'
				&& item.pipelines.any(it.id.contains('.route')) && item.gateway.revision == '' {
				return error('请先升级远端运行包，再重新连接以读取网关路由。')
			}
		}
	}
	if command.rollback_from == '' && command.local_project.gateway_change.revision == '' {
		prepare_application_frontend(command.local_project, command.build_frontend, s.job)!
	}
	id := new_remote_id()!
	dir := os.join_path(os.dir(p.config_path), '.desktop-deployments', id)
	s.shell('set -eu\numask 077\np=' + shell_quote(os.dir(p.config_path)) + '\n[ ! -L "$p/.desktop-deployments" ]\nmkdir -p "$p/.desktop-deployments"\nmkdir -m 700 ' + shell_quote(dir) + '\n', 5000)!
	mut prepared := false
	defer { if !prepared { s.shell('rm -rf -- ' + shell_quote(dir), 3000) or {} } }
	mut fingerprint := ''
	mut checksum := ''
	if command.rollback_from != '' {
		checksum = s.stage_application_rollback(command, p, dir, id)!
	} else {
		fingerprint, checksum = s.upload_application_payload(command, dir, id)!
	}
	request := runtime_upgrade.DeploymentRequest{ id: id, server_root: s.state.root, config_path: p.config_path, runtime_id: p.runtime_id, admin_port: p.admin_port, token: p.token, expected_boot: instance.boot_id, expected_revision: instance.effective_revision, payload_hash: checksum }
	script := 'set -eu\numask 077\nprintf %s ' + shell_quote(base64.encode_str(json.encode(request))) + ' | base64 -d > ' + shell_quote(dir + '/request.json') + '\n' + shell_quote(runtime.path + '/vhttpd') + ' --workbench-deploy-prepare ' + shell_quote(dir + '/request.json')
	response := s.shell_limited(script, 30000, 8 * 1024 * 1024) or {
		if command.local_project.gateway_change.revision != '' {
			if err.msg() in [app_bundle.gateway_match_upgrade, app_bundle.gateway_timeout_upgrade] {
				return err
			}
			return error('远端路由预检失败，请重新打开网关并检查目标监听、凭据绑定和运行包版本。')
		}
		return error('远端安装预检失败：请检查应用标识、监听端口、资源引用和入口文件；独立应用不能声明环境配置。原实例仍在运行。') }
	preview := json.decode[ApplicationDeploymentPreview](response.trim_space()) or { return error('部署预览无效，未停止目标实例。') }
	if preview.id != id || preview.config_path != p.config_path {
		return error('部署目标发生变化，请重新预览。')
	}
	// The runtime removes transient request and staging metadata on completion.
	// Save the portable artifact and its lineage for explicit MCP rollback.
	if command.release_app_id != '' {
		s.shell(application_artifact_script('retain ' + shell_quote(dir) + ' ' + shell_quote(checksum)), 30000) or {
			return error('release_artifact_retention_failed')
		}
	}
	prepared = true
	s.pending_deployment = request
	s.deployment_local_project = command.local_project
	s.deployment_fingerprint = fingerprint
	s.deployment_rollback = command.rollback_from != ''
	s.deployment_component_id = command.component_id
 s.deployment_installation_id = command.target_installation_id
 s.deployment_adopt_engines=command.adopt_engines.clone()
	s.state = ServerSnapshot{ ...s.state, deployment_preview: preview, message: '预检通过。源码、静态资源和 include 将一起部署；监听端口与认证沿用远端。' }
}

fn (s &ServerSession) upload_application_payload(command ServerCommand, dir string, id string) !(string, string) {
	payload := if command.adopt_engines.len > 0 {app_bundle.collect_component_adoption(command.local_project.workdir,command.local_project.config_path,id,command.component_id,command.adopt_engines)!} else {deployment_payload_target(command.local_project,id,command.component_id,command.target_installation_id)!}
	text := json.encode(app_bundle.Payload{ ...payload, fingerprint: '' })
	local := os.join_path(os.temp_dir(), 'vh-application-' + id)
	os.mkdir(local, mode: 0o700)!
	defer { os.rmdir_all(local) or {} }
	archive := os.join_path(local, 'payload.json')
	write_project_contents(create_project_file(archive)!, text)!
	mut args := ['-O', '-o', 'ControlPath=' + s.directory + '/control', '-o', 'ControlMaster=no',
		'-o', 'BatchMode=yes', '-o', 'ProxyCommand=false']
	$if windows { args = windows_auth_options(s.server); args.insert(0, '-O') }
 if s.server.ssh_port > 0 { args << ['-P', s.server.ssh_port.str()] }
	destination := if s.server.ssh_user == '' {
		s.server.ssh_host
	} else {
		s.server.ssh_user + '@' + s.server.ssh_host
	}
	// All paths are quoted for legacy scp's remote shell; no password is an argument.
	args << [archive, destination + ':' + shell_quote(dir + '/payload.json')]
	$if windows { s.windows_scp(args, 120000)! } $else { s.job.command(s.scp_executable, args, 120000)! }
	return payload.fingerprint, sha256.hexhash(text)
}

fn (mut s ServerSession) deploy_application(command ServerCommand) ! {
	r := s.pending_deployment
	if r.id == '' || command.deployment_id != r.id {
		return error('部署预览已失效，请重新预览。')
	}
	if r.id == s.mcp_release_plan.id && command.mcp_release.plan_id != r.id {
		return error('MCP release requires approval through its apply tool')
	}
	if !s.deployment_rollback {
		payload := if s.deployment_adopt_engines.len > 0 {app_bundle.collect_component_adoption(s.deployment_local_project.workdir,s.deployment_local_project.config_path,r.id,s.deployment_component_id,s.deployment_adopt_engines)!} else {deployment_payload_target(s.deployment_local_project,r.id,s.deployment_component_id,s.deployment_installation_id)!}
		if payload.fingerprint != s.deployment_fingerprint {
			return error('本地项目在预览后发生变化，请重新预览后部署。')
		}
	}
	if command.action == .mcp_release {
		req := command.mcp_release
		if req.deadline <= time.now().unix() || s.mcp_release_plan.expires <= time.now().unix()
			|| req.access.is_revoked() || req.access.selection().generation != req.generation {
			return error('stale_release_plan: prepare again')
		}
	}
	app_variables.validate_deployment_input(s.state.deployment_preview.missing_variables, command.deployment_variables) or {
		return error(component_variable_hint(err.msg()))
	}
	runtime := select_remote_runtime(s.state.runtimes, r.runtime_id)!
	dir := os.join_path(os.dir(r.config_path), '.desktop-deployments', r.id)
	status := ApplicationDeploymentStatus{ id: r.id, config_path: r.config_path, phase: 'validating' }
	script := 'set -eu\numask 077\nstatus=' + shell_quote(base64.encode_str(json.encode(status))) + '\nproject=' + shell_quote(os.dir(r.config_path)) + '\nid=' + shell_quote(r.id) + '\ndir=' + shell_quote(dir) + '\nrequest=' + shell_quote(base64.encode_str(json.encode(r))) + '\nbinary=' + shell_quote(runtime.path + '/vhttpd') + '\n' + (if command.deployment_variables.len == 0 { '' } else { 'variables=' + shell_quote(base64.encode_str(json.encode(command.deployment_variables))) + '\n' }) + $embed_file('remote_scripts/deploy.sh').to_string()
	if script.len > 16000 && command.deployment_variables.len > 0 {
		return error(component_variable_hint('application_variables_required'))
	}
	installation := s.state.deployment_preview.installation
 if installation.id != '' && s.deployment_local_project.gateway_change.revision == '' {
  profiles := s.state.projects.filter(it.config_path == r.config_path)
  if profiles.len != 1 {return error('application_binding_ambiguous')}
  record_application_binding(ApplicationBinding{app_id:installation.app_id,installation_id:installation.id,source:s.deployment_local_project,server_id:s.server.id,environment_id:profiles[0].id,config_path:r.config_path,component:installation.component,engines:installation.engines,operation_id:r.id,fingerprint:installation.fingerprint,version:installation.version,phase:'pending'})!
 }
 s.state = ServerSnapshot{ ...s.state, deployment_preview: ApplicationDeploymentPreview{}, deployments: s.state.deployments.filter(it.config_path != r.config_path), message: '部署已交由远端执行。短暂停机后自动检查整项目生效；失败时恢复原应用。' }
	mut statuses := s.state.deployments.clone()
	statuses << status
	s.state = ServerSnapshot{ ...s.state, deployments: statuses }
	s.pending_deployment = runtime_upgrade.DeploymentRequest{}
	s.shell(script, 8000) or {
		s.state = ServerSnapshot{ ...s.state, message: '部署提交结果待确认，远端可能已开始执行；重新连接查看结果，不会重复提交。' }
		return
	}
}

fn (mut s ServerSession) poll_deployments() ! {
	mut statuses := []ApplicationDeploymentStatus{}
	mut completed := false
	for prior in s.state.deployments {
		if prior.finished() {
			statuses << prior
			continue
		}
		path := os.join_path(os.dir(prior.config_path), '.desktop-deployments', prior.id, 'status.json')
		raw := s.shell('set -eu\np=' + shell_quote(path) + '\n[ ! -L "$p" ] && [ -f "$p" ] && [ "$(wc -c < "$p")" -le 16384 ]\nbase64 < "$p"', 5000)!
		status := json.decode[ApplicationDeploymentStatus](base64.decode_str(raw.replace('\n', '')))!
		if status.id != prior.id || status.config_path != prior.config_path {
			return error('部署状态不匹配，请重新连接服务器。')
		}
		if status.finished() {
            complete_application_binding(status.id,status.phase == 'completed')!
            completed = true
        }
		statuses << status
	}
	s.state = ServerSnapshot{ ...s.state, deployments: statuses }
	if completed { s.discover_projects()! }
	s.next_deployment_probe = time.ticks() + 1500
}

pub fn application_deployment_title(status ApplicationDeploymentStatus) string {
	return match status.phase {
		'validating' { '正在检查部署条件' }
		'stopping' { '正在停止运行环境' }
		'switching' { '正在写入代码与 include' }
		'starting' { '正在启动并检查全部应用' }
		'rolling_back' { '部署失败，正在恢复原应用' }
		'completed' { '安装/部署成功 · 配置已生效' }
		'rolled_back' { '安装/部署失败 · 原环境已恢复' }
		'rollback_failed' { '恢复未完成 · 请检查远端日志' }
		else { '部署未完成 · 原应用未切换或需要检查' }
	}
}

pub fn application_deployment_hint(reason string) string {
	if reason.starts_with('application_variables_') { return component_variable_hint(reason) }
	return match reason {
		'' { '' }
		'project_root_required' {
			'配置入口需位于本地项目工作目录。请重新选择项目根目录。'
		}
		'invalid_component_source', 'invalid_component_bundle' { '请选择应用根目录中的组件入口，并使用 1–64 位字母、数字、短横线或下划线作为安装目录名。' }
		'component_environment_definition_forbidden' { '组件不能声明 Admin、共享资源或进程配置，请移至目标运行环境的配置中。' }
		'component_already_installed' { '目标安装目录已存在。请从已关联应用的“更新应用”入口更新，或选择新的安装目录。' }
		'invalid_component_include', 'component_include_format' { '请检查组件内相对 include 和主配置的 include 声明。' }
		'component_listener_conflict' { '业务监听与已有应用或 Admin 端口冲突，请调整组件监听后重新预览。' }
		'deployment_requires_v2' { '应用部署目前支持 version = 2 的项目。' }
		'include_outside_project', 'project_symlink_not_supported', 'unsafe_bundle_path',
		'absolute_application_path', 'entry_not_in_bundle' {
			'项目包含越界来源、绝对应用路径或符号链接，请整理为项目目录内的相对路径后重试。'
		}
		'application_bundle_too_large' {
			'应用包超过首版限制（64 MiB、4096 个文件、单文件 16 MiB），请精简构建产物。'
		}
		'listener_mapping_required' {
			'本地与远端的监听标识和协议需一致。请先在远端配置监听，端口与认证将沿用远端。'
		}
		'remote_credential_required' {
			'应用需要新的认证配置，请先在远端 Admin UI 配置，避免上传本地凭据。'
		}
		'deployment_preview_stale', 'instance_not_effective' {
			'目标实例或文件已变化，请完成配置生效并重新预览。'
		}
		'startup_or_effectiveness_timeout', 'new_process_exited' {
			'新应用未能启动或就绪，已尝试恢复原应用；请核对部署结果和日志。'
		}
		else {
            hint := application_identity_hint(reason)
            if hint != reason {return hint}
			'请检查项目来源、完整 include 及远端运行日志，然后重新预览部署。'
		}
	}
}

fn deployment_payload(project Project, id string, component string) !app_bundle.Payload {
    if component != '' { return app_bundle.collect_component(project.workdir, project.config_path, id, component) or {return error(application_deployment_hint(err.msg()))} }
    return app_bundle.collect(project.workdir, project.config_path, id)
}

fn deployment_payload_target(project Project, id string, component string, installation_id string) !app_bundle.Payload {
 if project.gateway_change.revision != '' {
  return app_bundle.gateway_payload(id,component,installation_id,project.gateway_change)
 }
 if installation_id != '' {
  return app_bundle.collect_component_update(project.workdir,project.config_path,id,component,installation_id)!
 }
 return deployment_payload(project,id,component)
}


pub fn component_variable_hint(reason string) string {
	return match reason {
		'application_variables_required' { '请填写全部必填变量，变量内容合计不得超过 8 KB。' }
		'application_variables_target_changed' { '目标应用的变量配置已变化，请重新生成部署预览。' }
		'application_variables_rollback_failed' { '部署失败，无法恢复应用变量。' }
		else { '无法保存目标应用变量，请检查运行目录权限。' }
	}
}


fn target_deployment_installation(apps []RuntimeApplication, component string, app_id string) !string {
	mut installation_id := ''
	for target in apps {
		if target.identity.component != component { continue }
		if target.identity.app_id != app_id || target.identity.installation_id == '' || target.identity_error != '' {
			return error('目标环境已有其他应用占用这个安装目录，请选择另一个目录。')
		}
		if installation_id != '' && installation_id != target.identity.installation_id {
			return error('application_binding_ambiguous')
		}
		installation_id = target.identity.installation_id
	}
	return installation_id
}
