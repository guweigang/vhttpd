module host

import app_variables
import crypto.rand
import crypto.sha256
import encoding.base64
import json2 as json
import os
import runtime_upgrade
import time

// A remote target is either SSH access or an authenticated Relay endpoint.
pub struct RemoteServer {
pub:
	id            string
	name          string
	transport     string = 'ssh'
	ssh_host      string
	ssh_user      string
	ssh_port      int
	identity_file string
	auth_method   string = 'key'
	relay_url     string
	relay_id      string = 'workbench'
	relay_token   string @[omitempty]
}

pub fn (s RemoteServer) is_relay() bool {
	return s.transport.trim_space().to_lower() == 'relay'
}

pub fn (s RemoteServer) validate() ! {
	if s.is_relay() {
		if s.id.trim_space() == '' || s.name.trim_space() == '' {
			return error('请填写连接名称。')
		}
		validate_relay_target_url(s.relay_url)!
		if s.relay_id.trim_space() == '' {
			return error('请填写 Relay ID（默认 workbench）。')
		}
		if s.relay_token.trim_space() == '' {
			return error('请填写 Relay Access Token。')
		}
		return
	}
	// Reuse the transport validation without inventing an Admin credential.
	RemoteProfile{id: s.id, name: s.name, ssh_host: s.ssh_host, ssh_user: s.ssh_user,
		ssh_port: s.ssh_port, identity_file: s.identity_file, auth_method: s.auth_method,
		token: 'transport-validation-only'}.validate()!
}

pub fn load_remote_servers() ![]RemoteServer {
	path := os.join_path(workbench_data_dir(), 'remote-servers.json')
	if !os.exists(path) { return []RemoteServer{} }
	if os.is_link(path) || os.file_size(path) > 1048576 { return error('服务器记录无效。') }
	os.chmod(path, 0o600)!
	items := json.decode[[]RemoteServer](os.read_file(path)!)!
	validate_remote_servers(items)!
	return items
}

fn validate_remote_servers(items []RemoteServer) ! {
	if items.len > 128 { return error('最多保存 128 台服务器。') }
	mut ids := map[string]bool{}
	for item in items {
		item.validate()!
		if item.id in ids { return error('服务器编号重复。') }
		ids[item.id] = true
	}
}

pub fn save_remote_servers(items []RemoteServer) ! {
	validate_remote_servers(items)!
	os.mkdir_all(workbench_data_dir())!
	os.chmod(workbench_data_dir(), 0o700)!
	path := os.join_path(workbench_data_dir(), 'remote-servers.json')
	if os.is_link(path) { return error('服务器记录不能是符号链接。') }
	temp := path + '.' + new_remote_id()!
	defer { os.rm(temp) or {} }
	write_project_contents(create_project_file(temp)!, json.encode(items))!
	os.mv(temp, path)!
}

pub enum ServerAction { metrics application_variables takeover_auto  uninstall_application remove_environment remove_runtime relay_probe mcp_ordinary_relay mcp_package mcp_lifecycle mcp_inspect mcp_shared_config mcp_runtime_upgrade mcp_release mcp_hub mcp_public_ingress relay_logs relay_load relay_save relay_delete relay_deploy_prepare relay_deploy_commit relay_releases relay_rollback relay_vars_list relay_vars_upsert relay_target_logs relay_takeover connect trust disconnect inspect install create start upgrade prepare_deploy deploy discard_deploy shutdown }
pub struct ServerCommand {
pub:
	relay_env_id            string
	relay_source_dir        string
	relay_deployment_id     string
	relay_release_id        string
	relay_note              string
	relay_var_key           string
	relay_var_value         string
	relay_var_secret        bool
	relay_var_remove        string
	relay_takeover_action   string
	relay_takeover_accounts []string
	relay_takeover_lease_id string
	build_frontend bool
	metrics_session string
	metrics_reply chan ServerMetricsReply
	resolve_target_installation bool
	deployment_source_app_id string
	deployment_variables map[string]string
	application_variables ApplicationVariableRequest
	application_variable_copy_reply chan ApplicationVariableCopyResult
 takeover_auto AutoTakeoverRemoteRequest
	mcp_ordinary_relay McpOrdinaryRelayRequest
	mcp_package McpPackageRequest
	mcp_lifecycle McpLifecycleRequest
	mcp_inspect McpInspectRequest
	mcp_shared_config McpSharedConfigRequest
	mcp_hub McpHubRequest
	mcp_public_ingress_reply chan McpPublicIngress
	mcp_release McpReleaseRequest
	mcp_runtime_upgrade McpUpgradeRequest
	rollback_from string
	release_app_id string
	relay_probe_reply chan RelayProbeResult = chan RelayProbeResult{cap: 1}
	shared_relay SharedRelay
	relay_revision string
	sequence u64
	action ServerAction
	server RemoteServer
	password string
	host_key_id string
	archive string
	release_tag string
	runtime_id string
	initialize_environment bool
	component_id string
 target_installation_id string
 adopt_engines []string
	local_project Project
	deployment_id string
	project_id string
	name string
	template string = 'environment'
	web_port int = 19881
	admin_port int = 2018
}
pub struct RemoteRuntime {
pub:
	id string
	version string
	release_tag string
	path string
}

pub fn (runtime RemoteRuntime) label() string {
	return 'vhttpd ' + runtime.version + if runtime.release_tag != '' { ' · ' + runtime.release_tag } else if runtime.id == 'legacy' { ' · 原有运行包' } else { ' · ' + runtime.id[..if runtime.id.len > 19 { 19 } else { runtime.id.len }] }
}

fn remote_runtime_id_valid(id string) bool {
	return id == 'legacy' || (id.len == 71 && id.starts_with('sha256-') && id[7..].bytes().all(it.is_hex_digit()))
}

pub struct ServerSnapshot {
pub:
	sessions map[string]ServerSnapshot
	application_variables ApplicationVariableResult
	mcp_relay_previews []McpRelayPreview
	mcp_relay_preview McpRelayPreview
	mcp_relay_operations []McpRelayOperation
	mcp_relay_catalog_serial u64
	mcp_package_preview McpPackagePreview
	mcp_package_operations []McpPackageOperation
	mcp_registered_host RemoteServer
	mcp_lifecycle_preview McpLifecycleReport
	mcp_host_operations []McpHostOperation
	component_result OperationResult
	runtime_result OperationResult
	relay_catalog RelayCatalog
	relay_logs string
	relay_logs_project string
	relay_logs_error string
	sequence u64
	server RemoteServer
	server_id string
	connected bool
	busy bool
	error bool
	message string
	host_key RemoteHostKey
	host_key_changed bool
	platform string
	root string
	version string
	deployment_preview ApplicationDeploymentPreview
	mcp_release_preview McpReleasePreview
	mcp_upgrade_preview McpUpgradePreview
	mcp_shared_config_preview McpSharedConfigReport
	deployments []ApplicationDeploymentStatus
	relay_capabilities RelayTargetCapabilities
	relay_environments []RelayManagedEnvironment
	relay_preview      RelayDeployPreview
	relay_deploy_result RelayDeployResult
	relay_releases     []RelayRelease
	relay_vars         []RelayEnvVar
	relay_logs_items   []RelayFunctionLog
	relay_takeover_status string
	upgrades []RemoteRuntimeUpgrade
	runtimes []RemoteRuntime
	release_tag string
	control_path string
	// Creation remains visible until the UI acknowledges it with inspect.
	created RemoteProfile
	projects []RemoteProfile
	creation_names []string
	creation_ports []int
	discovery_revision u64
	discovery_message string
}
pub struct ServerWorker {
pub:
	commands chan ServerCommand = chan ServerCommand{cap: 8}
	snapshots chan ServerSnapshot = chan ServerSnapshot{cap: 1}
	done chan bool = chan bool{cap: 1}
	job RuntimeJob
}
pub fn new_server_worker() ServerWorker {
	w := ServerWorker{}
	spawn server_supervise(w, ssh_tool('ssh'))
	return w
}

@[heap]
struct ServerSession {
mut:
	sequence u64
 takeover_plans map[string]AutoTakeoverRemotePlan
 takeover_forwards map[string]&RemoteManager
	ssh_executable string = ssh_tool('ssh')
	scp_executable string = ssh_tool('scp')
	server RemoteServer
	relay_client &RelayTargetClient = unsafe { nil }
	process &os.Process = unsafe { nil }
	prompts &RemoteAskpass = unsafe { nil }
	directory string
 windows_ticket string
 ready_output string
	diagnostics string
	pending_deployment runtime_upgrade.DeploymentRequest
	deployment_rollback bool
	mcp_release_plan McpReleasePlan
	mcp_upgrade_plan McpUpgradePlan
	mcp_config_plan McpSharedConfigPlan
	mcp_relay_plans map[string]McpOrdinaryRelayPlan
	mcp_relay_operations []McpRelayOperation
	mcp_relay_catalog_serial u64
	mcp_package_plan McpPackagePlan
	mcp_package_artifacts map[string]McpPackageArtifact
	mcp_package_operations []McpPackageOperation
	mcp_lifecycle_plan McpLifecyclePlan
	mcp_host_operations []McpHostOperation
	mcp_connect_request McpLifecycleRequest
	deployment_local_project Project
	deployment_fingerprint string
	deployment_component_id string
 deployment_installation_id string
 deployment_adopt_engines []string
	next_deployment_probe i64
	next_upgrade_probe i64
	deadline i64
	state ServerSnapshot
	job RuntimeJob
}

fn (mut s ServerSession) close() {
 for key in s.takeover_forwards.keys() { mut forward := s.takeover_forwards[key] or { continue }; close_takeover_transport(mut forward) }
 s.takeover_forwards.clear()
 // Keep temporary database cleanup records across reconnects.
 for id, plan in s.takeover_plans {
     if plan.forward_key == '' { s.takeover_plans.delete(id) }
 }
	if s.pending_deployment.id!='' && s.state.connected { s.discard_deployment() or {} }
	s.pending_deployment=runtime_upgrade.DeploymentRequest{}
	s.deployment_fingerprint=''
	s.mcp_release_plan = McpReleasePlan{}
	s.mcp_upgrade_plan = McpUpgradePlan{}
	s.mcp_config_plan = McpSharedConfigPlan{}
	s.deployment_local_project=Project{}
 $if windows { revoke_windows_session(s.windows_ticket) }
 s.windows_ticket = ''
 s.ready_output = ''
	if !isnil(s.relay_client) {
		s.relay_client.close()
		s.relay_client = unsafe { nil }
	}
	if !isnil(s.prompts) { s.prompts.close(); s.prompts = unsafe { nil } }
	if !isnil(s.process) {
		s.process.signal_term()
		until := time.ticks() + 1000
		for s.process.is_alive() && time.ticks() < until { time.sleep(20 * time.millisecond) }
		if s.process.is_alive() { s.process.signal_kill() }
		s.process.wait()
		s.process.close()
		s.process = unsafe { nil }
	}
	if s.directory != '' { os.rmdir_all(s.directory) or {} }
	s.directory = ''
	s.state = ServerSnapshot{message: '服务器连接已断开；远端实例继续运行。'}
}

fn (s &ServerSession) destination_args() []string {
	mut args := []string{}
	if s.server.ssh_port > 0 { args << ['-p', s.server.ssh_port.str()] }
	if s.server.ssh_user != '' { args << ['-l', s.server.ssh_user] }
	args << s.server.ssh_host
	return args
}

fn (mut s ServerSession) connect(server RemoteServer, password string) ! {
	server.validate()!
	if server.is_relay() {
		s.close()
		s.server = server
		mut client := connect_relay_target(server.relay_url, server.relay_id, server.relay_token)!
		s.relay_client = client
		caps := client.fetch_capabilities() or {
			s.close()
			return err
		}
		envs := client.list_environments() or {
			s.close()
			return err
		}
		s.state = ServerSnapshot{
			server:             server
			server_id:          server.id
			connected:          true
			busy:               false
			error:              false
			platform:           'relay:' + caps.mode
			message:            '已通过鉴权 Relay 连接（${caps.principal.email}），共发现 ${envs.len} 个托管环境。'
			relay_capabilities: caps
			relay_environments: envs
		}
		return
	}
	if server.auth_method == 'password' { validate_ssh_password(password)! }
	if server.auth_method == 'key' && server.identity_file != '' && !os.is_file(server.identity_file) { return error('SSH 私钥不存在。') }
	s.close()
	s.server = server
	proxy := ssh_proxy_route(s.ssh_executable, s.destination_args(), server.ssh_host, server.ssh_port)!
	s.directory = os.join_path($if windows { os.temp_dir() } $else { '/tmp' }, 'vh-host-' + new_remote_id()!)
	os.mkdir(s.directory, mode: 0o700)!
	mut args := ['-N', '-T', '-M', '-S', s.directory + '/control', '-o', 'ControlPersist=no',
		'-o', 'StrictHostKeyChecking=ask', '-o', 'FingerprintHash=sha256', '-o', 'UpdateHostKeys=no',
		'-o', 'ForwardAgent=no', '-o', 'ForkAfterAuthentication=no', '-o', 'ConnectTimeout=8', '-o', 'ServerAliveInterval=10', '-o', 'ServerAliveCountMax=2']
	 $if windows { args = ['-T', '-o', 'ControlMaster=no', '-o', 'ControlPath=none', '-o','StrictHostKeyChecking=ask', '-o','FingerprintHash=sha256','-o','UpdateHostKeys=no','-o','ForwardAgent=no','-o','ConnectTimeout=8','-o','ServerAliveInterval=10','-o','ServerAliveCountMax=2'] }
 if server.auth_method == 'password' {
		args << ['-o', 'BatchMode=no', '-o', 'PasswordAuthentication=yes', '-o', 'PreferredAuthentications=password', '-o', 'PubkeyAuthentication=no',
			'-o', 'KbdInteractiveAuthentication=no', '-o', 'NumberOfPasswordPrompts=1']
	} else {
		args << ['-o', 'BatchMode=no', '-o', 'PasswordAuthentication=no', '-o', 'KbdInteractiveAuthentication=no']
		if server.identity_file != '' { args << ['-i', server.identity_file] }
	}
	args << proxy.options
	s.prompts = new_remote_prompt_session(password, server.auth_method == 'password', os.user_os() == 'windows')!
 $if windows { s.windows_ticket = register_windows_session(server, s.prompts)! }
	args << s.destination_args()
 $if windows { args << "printf 'VHTTPD_SSH_READY\n'; while :; do sleep 60; done" }
	s.process = os.new_process(s.ssh_executable)
	s.process.set_args(args)
	s.process.set_redirect_stdio()
 $if windows { s.process.create_no_window = true }
	s.process.set_environment(proxy.environment(s.prompts.environment()))
 $if windows { s.process.set_work_folder(os.dir(os.executable())) }
	s.process.run()
	s.diagnostics = ''
	s.deadline = time.ticks() + 15000
	s.state = ServerSnapshot{server: server, server_id: server.id, busy: true, message: '正在连接服务器；不需要 Admin Token。'}
}

// Mux commands cannot fall back to another SSH authentication when disconnected.
fn (s &ServerSession) mux_args() []string {
	 $if windows { mut args := windows_auth_options(s.server); args.insert(0, '-T'); return args }
 return ['-T', '-S', s.directory + '/control', '-o', 'ControlMaster=no', '-o', 'BatchMode=yes', '-o', 'ProxyCommand=false']
}

fn (s &ServerSession) shell(script string, timeout i64) !string {
	return s.shell_limited(script, timeout, 65536)
}

fn (s &ServerSession) shell_limited(script string, timeout i64, max_output int) !string {
	if !s.state.connected || !s.session_available() { return error('请先连接服务器。') }
	// Bounded scripts fit in the SSH stdin pipe. Secrets never become files or arguments.
	if script.len > 16000 { return error('部署配置过大。') }
	mut child := os.new_process(s.ssh_executable)
	mut args := s.mux_args()
	args << s.destination_args()
	args << '/bin/sh -s'
	child.set_args(args)
 $if windows { child.set_environment(windows_session(s.windows_ticket)!.broker.environment()); child.set_work_folder(os.dir(os.executable())); child.create_no_window = true }
	child.set_redirect_stdio_merged()
	child.use_pgroup = true
	child.run()
	defer { child.close() }
	child.stdin_write(script + '\nexit\n')
	$if !windows {
 os.fd_close(child.stdio_fd[0])
 child.stdio_fd[0] = -1
 }
	until := time.ticks() + timeout
	mut output := ''
	for {
		for _ in 0 .. 8 {
			if !child.is_pending(.stdout) { break }
			output += child.stdout_read()
		}
		if output.len > max_output || time.ticks() > until {
			child.signal_pgkill(); child.signal_kill(); child.wait()
			return error('服务器操作超时或输出过多；请刷新运行环境确认结果。')
		}
		select { _ := <-s.job.cancel { child.signal_pgkill(); child.signal_kill(); child.wait(); return error('操作已取消，请刷新服务器状态。') } else {} }
		if !child.is_alive() { break }
		time.sleep(20 * time.millisecond)
	}
	child.wait()
	for child.is_pending(.stdout) { part := child.stdout_read(); if part == '' { break }; output += part }
	if output.len > max_output { return error('服务器返回数据过多，请缩小项目管理范围。') }
	if child.code != 0 {
		// Raw shell/config output is never rendered: it can contain credentials.
		mut reason := '远端命令失败，请检查服务器权限、磁盘空间和运行包兼容性。'
		for line in output.split_into_lines() {
			if line.starts_with('VHTTPD_ERROR:') && line.len < 220 { reason = line.all_after('VHTTPD_ERROR:') }
		}
		return error(reason)
	}
	return output
}

fn (mut s ServerSession) inspect() ! {
	if s.server.is_relay() {
		if isnil(s.relay_client) || !s.relay_client.is_connected() {
			return error('Relay 连接已断开，请重新连接。')
		}
		caps := s.relay_client.fetch_capabilities()!
		envs := s.relay_client.list_environments()!
		s.state = ServerSnapshot{
			...s.state
			connected:          true
			error:              false
			platform:           'relay:' + caps.mode
			message:            '已刷新托管环境列表，共 ${envs.len} 个环境。'
			relay_capabilities: caps
			relay_environments: envs
		}
		return
	}
	output := s.shell($embed_file('remote_scripts/inspect.sh').to_string(), 12000)!
	mut platform := ''
	mut root := ''
	mut records := []string{}
	for line in output.split_into_lines() {
		if line.starts_with('VHTTPD_PLATFORM:') { platform = line.all_after(':') }
		if line.starts_with('VHTTPD_ROOT:') { root = base64.decode_str(line.all_after(':')) }
		if line.starts_with('VHTTPD_RUNTIME:') { records << line }
	}
	if platform !in ['linux-amd64', 'linux-arm64'] || !root.starts_with('/') || root.contains('\n') { return error('当前只支持 Linux amd64 / arm64 服务器。') }
	runtimes := parse_remote_runtimes(records, root)!
	first := if runtimes.len > 0 { runtimes[0] } else { RemoteRuntime{} }
	s.state = ServerSnapshot{...s.state, platform: platform, root: root, version: first.version, runtimes: runtimes, release_tag: first.release_tag, error: false, created: RemoteProfile{},
		message: if runtimes.len == 0 { '服务器已连接，尚未安装运行包。先安装，再创建实例。' } else { '运行包已就绪。新建实例时选择版本；下载其他版本不会影响已有实例。' }}
	s.discover_projects()!
}

fn (mut s ServerSession) tick() {
	if isnil(s.process) { return }
 $if windows { for _ in 0 .. 8 { part := s.process.stdout_read(); if part == "" { break }; joined := s.ready_output + part; s.ready_output = if joined.len > 4096 { joined[joined.len-4096..] } else { joined } } }
	for _ in 0 .. 8 { part := s.process.stderr_read(); if part == '' { break }; s.diagnostics = (s.diagnostics + part).limit(16384) }
	if !isnil(s.prompts) {
		select { key := <-s.prompts.challenges { s.state = ServerSnapshot{...s.state, host_key: key, message: '首次连接：请核对并确认主机指纹。'} } else {} }
	}
	if !s.process.is_alive() {
		changed := s.diagnostics.contains('REMOTE HOST IDENTIFICATION HAS CHANGED') || s.diagnostics.contains('REVOKED HOST KEY') || s.diagnostics.contains('POSSIBLE DNS SPOOFING')
		mut fingerprint := ''
		for word in s.diagnostics.fields() { if word.starts_with('SHA256:') { fingerprint = word.trim_right('.'); break } }
		s.close()
		s.state = ServerSnapshot{server_id: s.server.id, error: true, host_key_changed: changed, host_key: RemoteHostKey{fingerprint: fingerprint},
			message: if changed { '主机指纹已变化，连接已阻止；请核对服务器，不会自动覆盖信任记录。' } else { 'SSH 连接失败或已断开。请检查主机、端口及认证信息后重试。' }}
		return
	}
	if s.state.connected {
  if time.ticks() > s.next_upgrade_probe && s.state.upgrades.any(!it.finished()) { s.poll_upgrades() or { s.state = ServerSnapshot{...s.state, error: true, message: '升级仍由远端执行，暂时无法读取结果；请重新连接查看。'}; s.next_upgrade_probe = time.ticks() + 5000 } }
  if time.ticks()>s.next_deployment_probe && s.state.deployments.any(!it.finished()) { s.poll_deployments() or { s.state = ServerSnapshot{...s.state,error:true,message:'部署仍由远端执行，暂时无法读取结果；请重新连接查看。'}; s.next_deployment_probe=time.ticks()+5000 } }
  return
 }
	if s.state.host_key.id != '' { return }
	if s.transport_ready() {
		s.state = ServerSnapshot{...s.state, connected: true, busy: false, control_path: s.session_reference()}
		$if !windows { if !isnil(s.prompts) { s.prompts.close(); s.prompts = unsafe { nil } } }
		s.inspect() or { s.state = ServerSnapshot{...s.state, error: true, message: err.msg()} }
	} else if time.ticks() > s.deadline {
		s.close()
		s.state = ServerSnapshot{server_id: s.server.id, error: true, message: 'SSH 连接超时，请检查服务器和认证信息。'}
	}
}

fn validate_remote_project(command ServerCommand) ! {
	name := command.name
	if name.len < 1 || name.len > 64 || !name.bytes().all(it.is_alnum() || it in [u8(`-`), `_`]) || !name[0].is_alnum() { return error('实例名称使用 1–64 位字母、数字、短横线或下划线，并以字母或数字开头。') }
	if command.template != 'environment' && (command.web_port < 1024 || command.web_port > 65535 || command.admin_port < 1024 || command.admin_port > 65535 || command.web_port == command.admin_port) { return error('监听与 Admin 使用不同的 1024–65535 端口。') }
	if command.admin_port < 1024 || command.admin_port > 65535 { return error('Admin 端口使用 1024–65535。') }
	if !project_templates().any(it.id == command.template) { return error('请选择 vjsx 模板。') }
}

fn (mut s ServerSession) create(command ServerCommand) ! {
	validate_remote_project(command)!
	s.discover_projects()!
	runtime := select_remote_runtime(s.state.runtimes, command.runtime_id)!

	template := project_templates().filter(it.id == command.template)[0]
	if template.id == 'environment' {
		version := s.shell(shell_quote(runtime.path + '/vhttpd') + ' --workbench-component-version', 8000) or {return error('基础环境需要支持独立应用的新运行包，请先升级。')}
		if version.trim_space() !in ['1','2','3','4'] {return error('基础环境需要支持独立应用的新运行包，请先升级。')}
	}
	mut profiles := load_remote_profiles()!
	previous := profiles.filter(it.server_id == s.server.id && it.name == command.name)
	if previous.len > 0 && previous[0].runtime_id != '' && previous[0].runtime_id != runtime.id { return error('该实例已绑定其他运行包，请选择原版本重试。') }
	if previous.len > 0 && previous[0].admin_port != command.admin_port { return error('该实例已创建；请使用原 Admin 端口重试，或换一个实例名称。') }
	token := if previous.len > 0 { previous[0].token } else { rand.bytes(32)!.hex() }
	config := template.config_text.replace('entry = "main.mts"', 'entry = "main.mjs"')
		.replace('runtime_profile = "node"', 'runtime_profile = "script"')
		.replace('port = ${if template.web_port == '' {'__unused__'} else {template.web_port}}', 'port = ${command.web_port}')
		.replace('port = ${template.admin_port}', 'port = ${command.admin_port}')
		.replace('local-development-only', token)
	profile := if previous.len > 0 { previous[0] } else { RemoteProfile{id: new_remote_id()!, server_id: s.server.id, name: command.name, ssh_host: s.server.ssh_host, ssh_user: s.server.ssh_user,
		ssh_port: s.server.ssh_port, auth_method: s.server.auth_method, identity_file: s.server.identity_file, admin_port: command.admin_port, token: token, config_path: s.state.root + '/instances/' + command.name + '/vhttpd.toml', runtime_id: runtime.id, runtime_path: runtime.path + '/vhttpd'}
	}
	// Persist before reporting success, so reconnect does not require copying a token.
	if previous.len == 0 { profiles << profile; save_remote_profiles(profiles)! }
	script := 'set -eu\numask 077\nruntime_id=' + shell_quote(runtime.id) + '\ninstance_id=' + shell_quote(profile.id) + '\nreuse=' + if previous.len > 0 { '1' } else { '0' } + '\nname=' + shell_quote(command.name) + '\nconfig=' + shell_quote(base64.encode_str(config)) + '\nsource=' + shell_quote(base64.encode_str(template.source_text)) + '\n' + $embed_file('remote_scripts/create.sh').to_string()
	s.shell(script, 20000)!
	s.discover_projects()!
	s.start_project(ServerCommand{project_id: profile.id})!
	s.state = ServerSnapshot{...s.state, created: profile, message: '实例已创建并启动，正在连接 Admin UI 并检查整项目生效状态。'}
}

fn shell_quote(value string) string { return "'" + value.replace("'", "'\"'\"'") + "'" }

fn (mut s ServerSession) install(archive_path string) ! {
	s.install_release(archive_path, '')!
}

fn (mut s ServerSession) install_release(archive_path string, tag string) ! {
	if s.state.platform == '' { return error('请先连接并识别服务器。') }
	temp := '/tmp/vh-package-' + new_remote_id()!
	os.mkdir(temp, mode: 0o700)!
	defer { os.rmdir_all(temp) or {} }
	mut archive := archive_path
	mut release_tag := if tag != '' { normalize_runtime_tag(tag)! } else { '' }
	if archive == '' {
		choice := resolve_runtime_download(s.state.platform, tag, s.job)!
		archive = download_runtime_files(choice, temp, s.job)!
		release_tag = choice.tag
	}
	validate_remote_archive(archive, s.state.platform, s.job)!
	// scp uses only the authenticated master; it cannot prompt or fall back.
	remote_name := 'vhttpd-upload-' + new_remote_id()! + '.tar.gz'
	mut args := ['-O', '-o', 'ControlPath=' + s.directory + '/control', '-o', 'ControlMaster=no', '-o', 'BatchMode=yes', '-o', 'ProxyCommand=false']
	$if windows { args = windows_auth_options(s.server); args.insert(0, '-O') }
 if s.server.ssh_port > 0 { args << ['-P', s.server.ssh_port.str()] }
	destination := if s.server.ssh_user == '' { s.server.ssh_host } else { s.server.ssh_user + '@' + s.server.ssh_host }
	args << [os.real_path(archive), destination + ':' + remote_name]
	$if windows { s.windows_scp(args, 120000)! } $else { s.job.command(s.scp_executable, args, 120000)! }
	expected := checksum_for(os.read_file(archive + '.sha256')!, os.file_name(archive))!
	s.shell('set -eu\numask 077\nrelease_tag=' + shell_quote(release_tag) + '\nupload=' + shell_quote(remote_name) + '\nexpected=' + shell_quote(expected) + '\nplatform=' + shell_quote(s.state.platform) + '\n' + $embed_file('remote_scripts/install.sh').to_string(), 30000)!
	s.inspect()!
}

fn validate_remote_archive(path string, platform string, job RuntimeJob) ! {
	name := 'vhttpd-${platform}'
	if os.file_name(path) != name + '.tar.gz' || !os.is_file(path) || os.file_size(path) > 268435456 || os.file_size(path + '.sha256') > 1048576 { return error('请选择对应架构的官方 .tar.gz 包，并将同名 .sha256 文件放在旁边。') }
	expected := checksum_for(os.read_file(path + '.sha256')!, os.file_name(path))!
	actual := sha256.sum(os.read_bytes(path)!).hex()
	if actual != expected { return error('SHA256 不匹配，未上传或安装，请重新下载运行包。') }
	listing := job.command('/usr/bin/tar', ['-tzf', path], 15000)!
	for item in listing.split_into_lines() {
		if item != name && !item.starts_with(name + '/') { return error('运行包目录无效。') }
		if item.split('/').any(it in ['..', '.']) || item.contains('\\') { return error('运行包包含不安全路径。') }
	}
	if !listing.split_into_lines().contains(name + '/vhttpd') || !listing.contains(name + '/admin/ui/index.html') { return error('运行包缺少 vhttpd 或 Admin UI，请使用新版 CI 完整包。') }
	types := job.command('/usr/bin/tar', ['-tvzf', path], 15000)!
	if types.split_into_lines().any(it.len > 0 && it[0] !in [u8(`-`), `d`]) { return error('运行包包含链接或特殊文件，无法安装。') }
}

fn (command ServerCommand) session_id() string {
	if command.server.id != '' { return command.server.id }
	return match command.action {
		.mcp_lifecycle { command.mcp_lifecycle.server.id }
		.mcp_package { command.mcp_package.host_id }
		.mcp_inspect { command.mcp_inspect.server_id }
		.mcp_shared_config { command.mcp_shared_config.server_id }
		.mcp_runtime_upgrade { command.mcp_runtime_upgrade.server_id }
		.mcp_release { command.mcp_release.server_id }
		else { '' }
	}
}

fn (mut s ServerSession) session_snapshot(id string) ServerSnapshot {
	return ServerSnapshot{...s.state, server_id: id, sequence: s.sequence,
		mcp_host_operations: s.mcp_host_operations.clone(), mcp_package_preview: s.mcp_package_plan.preview,
		mcp_package_operations: s.mcp_package_operations.clone(), mcp_relay_operations: s.mcp_relay_operations.clone(),
		mcp_relay_catalog_serial: s.mcp_relay_catalog_serial}
}

fn server_supervise(w ServerWorker, ssh_executable string) {
	mut sessions := map[string]&ServerSession{}
	mut global_session := &ServerSession{job: w.job}
	mut selected := ''
	defer {
		for _, mut session in sessions { session.close() }
		global_session.clear_mcp_downloads()
		global_session.close()
		w.done <- true
	}
	for {
		select {
			command := <-w.commands {
				if command.action == .shutdown { return }
				id := command.session_id()
				mut s := global_session
				if id != '' {
					s = sessions[id] or { &ServerSession{job: w.job, server: command.server, ssh_executable: ssh_executable} }
					sessions[id] = s
					if command.action != .mcp_public_ingress { selected = id }
				}
				if command.action == .mcp_public_ingress {
					result := s.inspect_mcp_public_ingress(command) or { McpPublicIngress{error: err.msg()} }
					command.mcp_public_ingress_reply <- result
					continue
				}
				if command.action == .mcp_ordinary_relay {
					s.handle_ordinary_relay(command.mcp_ordinary_relay, w)
					continue
				}
				if command.action == .mcp_package {
					if id != '' && command.mcp_package.tool == 'runtime_install_prepare' {
						s.mcp_package_artifacts = global_session.mcp_package_artifacts.clone()
					}
					s.handle_mcp_package(command.mcp_package, w)
					continue
				}
				if command.action == .mcp_lifecycle {
					s.handle_mcp_lifecycle(command.mcp_lifecycle, w)
					continue
				}
				if command.action == .mcp_inspect {
					req := command.mcp_inspect
					value := s.mcp_inspect(req) or {
						req.reply <- DevelopmentReply{error: true, value: err.msg()}
						continue
					}
					req.reply <- DevelopmentReply{value: value}
					continue
				}
				if command.action == .mcp_shared_config {
					req := command.mcp_shared_config
					mut result := DevelopmentReply{}
					if value := s.mcp_shared_config(req) {
						result = DevelopmentReply{value: value}
					} else {
						result = DevelopmentReply{error: true, value: err.msg()}
					}
					s.state = ServerSnapshot{...s.state, mcp_shared_config_preview: s.mcp_config_plan.report}
					select { w.snapshots <- s.state {} else {} }
					req.reply <- result
					continue
				}
				if command.action == .mcp_hub {
					value := s.mcp_hub(command) or {
						command.mcp_hub.reply <- DevelopmentReply{error: true, value: err.msg()}
						continue
					}
					command.mcp_hub.reply <- DevelopmentReply{value: value}
					continue
				}
				if command.action == .mcp_runtime_upgrade {
					req := command.mcp_runtime_upgrade
					result := s.mcp_runtime_upgrade(req) or {
						req.reply <- DevelopmentReply{error: true, value: err.msg()}
						continue
					}
					req.reply <- DevelopmentReply{value: result}
					select { w.snapshots <- s.state {} else {} }
					continue
				}
				if command.action == .mcp_release {
					result := s.mcp_release(command.mcp_release) or {
						command.mcp_release.reply <- DevelopmentReply{error: true, value: err.msg()}
						continue
					}
					command.mcp_release.reply <- DevelopmentReply{value: result}
					select { w.snapshots <- s.state {} else {} }
					continue
				}
				if command.action == .takeover_auto {
                    result := s.auto_takeover_remote(command.takeover_auto) or {
                        command.takeover_auto.reply <- AutoTakeoverRemoteReply{error:true,message:err.msg()}
                        continue
                    }
                    command.takeover_auto.reply <- result
                    continue
                }
				if command.action == .metrics {
					command.metrics_reply <- s.sample_server_metrics(command)
					continue
				}
				if command.action == .relay_probe {
					result := s.probe_relay_draft(command) or { RelayProbeResult{stage: 'SSH', message: '远端测试未完成，请检查 SSH 连接、Python 3 和服务器状态后重试。'} }
					command.relay_probe_reply <- result
					continue
				}
				sequence := if command.sequence > 0 { command.sequence } else { s.sequence }
				s.sequence = sequence
				s.state = ServerSnapshot{...s.state, sequence: sequence, server_id: id}
				if command.action == .start { s.state = ServerSnapshot{ ...s.state, created: RemoteProfile{} } }
				if command.action in [.relay_load, .relay_save, .relay_delete, .install, .create, .start, .upgrade, .inspect, .prepare_deploy, .deploy, .discard_deploy, .uninstall_application, .remove_environment, .remove_runtime] {
					s.state = ServerSnapshot{...s.state, busy: true}
					select { w.snapshots <- s.state {} else {} }
				}
				mut failure := ''
				match command.action {
                    .uninstall_application, .remove_environment, .remove_runtime {
                        if command.server.id != s.server.id { failure='目标主机已变化，请重新选择。' } else {
                         match command.action {
                          .uninstall_application {s.uninstall_application(command) or {failure=err.msg()}}
                          .remove_environment {s.remove_environment(command) or {failure=err.msg()}}
                          .remove_runtime {s.remove_runtime(command) or {failure=err.msg()}}
                          else {}
                         }
                        }
                        s.state = ServerSnapshot{...s.state,component_result:OperationResult{sequence:sequence,action:command.action.str(),target:command.project_id,error:failure != '',message:if failure != '' {failure} else {s.state.message}}}
                    }

					.application_variables {
						if command.application_variables.change.action == 'copy' {
							mut copy_error := ''
							value := s.copy_remote_application_variable(command) or {
								copy_error = err.msg()
								''
							}
							// The one-shot reply stays out of retained server snapshots.
							command.application_variable_copy_reply <- ApplicationVariableCopyResult{
								value: value, error: copy_error
							}
						} else {
							view := s.edit_remote_application_variables(command) or {
								failure = err.msg()
								app_variables.View{}
							}
							s.state = ServerSnapshot{...s.state, application_variables: ApplicationVariableResult{
								sequence: sequence, view: view, error: failure
							}}
						}
					}
					.metrics, .takeover_auto, .relay_probe, .mcp_ordinary_relay, .mcp_package, .mcp_lifecycle, .mcp_inspect, .mcp_hub, .mcp_release, .mcp_runtime_upgrade, .mcp_shared_config, .mcp_public_ingress {}
					.relay_logs {s.read_relay_logs(command) or {s.state = ServerSnapshot{...s.state, relay_logs_error:'远端进程日志暂时不可用。'}}}
					.relay_load, .relay_save, .relay_delete {s.relay_catalog_operation(command) or {failure = err.msg()}}
					.relay_deploy_prepare {
						if isnil(s.relay_client) || !s.relay_client.is_connected() {
							failure = '请先连接 Relay 远端目标。'
						} else {
							preview := s.relay_client.prepare_deploy(command.relay_env_id, command.relay_source_dir,
								s.state.relay_capabilities.limits.max_bundle_files,
								s.state.relay_capabilities.limits.max_bundle_bytes) or {
								failure = err.msg()
								RelayDeployPreview{}
							}
							if failure == '' {
								s.state = ServerSnapshot{...s.state, error: false, relay_preview: preview, message: '预检通过：发现 ${preview.functions.len} 个函数、${preview.files.len} 个文件。'}
							}
						}
					}
					.relay_deploy_commit {
						if isnil(s.relay_client) || !s.relay_client.is_connected() {
							failure = '请先连接 Relay 远端目标。'
						} else {
							res := s.relay_client.commit_deploy(command.relay_env_id, command.relay_deployment_id, command.relay_note) or {
								failure = err.msg()
								RelayDeployResult{}
							}
							if failure == '' {
								envs := s.relay_client.list_environments() or { s.state.relay_environments }
								releases := s.relay_client.list_releases(command.relay_env_id, 20) or { s.state.relay_releases }
								s.state = ServerSnapshot{...s.state, error: false, relay_preview: RelayDeployPreview{}, relay_deploy_result: res, relay_environments: envs, relay_releases: releases, message: '零停机发布成功：当前生效版本 ${res.release_id}。'}
							}
						}
					}
					.relay_releases {
						if isnil(s.relay_client) || !s.relay_client.is_connected() {
							failure = '请先连接 Relay 远端目标。'
						} else {
							releases := s.relay_client.list_releases(command.relay_env_id, 20) or {
								failure = err.msg()
								[]RelayRelease{}
							}
							if failure == '' {
								s.state = ServerSnapshot{...s.state, error: false, relay_releases: releases}
							}
						}
					}
					.relay_rollback {
						if isnil(s.relay_client) || !s.relay_client.is_connected() {
							failure = '请先连接 Relay 远端目标。'
						} else {
							res := s.relay_client.rollback_release(command.relay_env_id, command.relay_release_id) or {
								failure = err.msg()
								RelayDeployResult{}
							}
							if failure == '' {
								envs := s.relay_client.list_environments() or { s.state.relay_environments }
								releases := s.relay_client.list_releases(command.relay_env_id, 20) or { s.state.relay_releases }
								s.state = ServerSnapshot{...s.state, error: false, relay_deploy_result: res, relay_environments: envs, relay_releases: releases, message: '已回滚至版本 ${res.active_release_id}。'}
							}
						}
					}
					.relay_vars_list {
						if isnil(s.relay_client) || !s.relay_client.is_connected() {
							failure = '请先连接 Relay 远端目标。'
						} else {
							vars := s.relay_client.list_vars(command.relay_env_id) or {
								failure = err.msg()
								[]RelayEnvVar{}
							}
							if failure == '' {
								s.state = ServerSnapshot{...s.state, error: false, relay_vars: vars}
							}
						}
					}
					.relay_vars_upsert {
						if isnil(s.relay_client) || !s.relay_client.is_connected() {
							failure = '请先连接 Relay 远端目标。'
						} else {
							mut set_items := []RelayEnvVarInput{}
							mut remove_keys := []string{}
							if command.relay_var_remove != '' {
								remove_keys << command.relay_var_remove
							} else if command.relay_var_key != '' {
								set_items << RelayEnvVarInput{
									key:       command.relay_var_key
									value:     command.relay_var_value
									is_secret: command.relay_var_secret
								}
							}
							s.relay_client.upsert_vars(command.relay_env_id, set_items, remove_keys) or { failure = err.msg() }
							if failure == '' {
								vars := s.relay_client.list_vars(command.relay_env_id) or { s.state.relay_vars }
								s.state = ServerSnapshot{...s.state, error: false, relay_vars: vars, message: '环境变量已保存并生效。'}
							}
						}
					}
					.relay_target_logs {
						if isnil(s.relay_client) || !s.relay_client.is_connected() {
							failure = '请先连接 Relay 远端目标。'
						} else {
							logs := s.relay_client.query_logs(command.relay_env_id, '', 50) or {
								failure = err.msg()
								[]RelayFunctionLog{}
							}
							if failure == '' {
								s.state = ServerSnapshot{...s.state, error: false, relay_logs_items: logs}
							}
						}
					}
					.relay_takeover {
						if isnil(s.relay_client) || !s.relay_client.is_connected() {
							failure = '请先连接 Relay 远端目标。'
						} else {
							status_json := s.relay_client.control_takeover(command.relay_takeover_action,
								command.relay_env_id, command.relay_takeover_accounts,
								command.relay_takeover_lease_id, 900000) or {
								failure = err.msg()
								''
							}
							if failure == '' {
								s.state = ServerSnapshot{...s.state, error: false, relay_takeover_status: status_json, message: 'Takeover 状态已更新。'}
							}
						}
					}
					.connect { s.connect(command.server, command.password) or { s.close(); failure = err.msg() } }
					.trust {
						if !isnil(s.prompts) && command.host_key_id != '' && command.host_key_id == s.state.host_key.id && !s.state.host_key_changed {
							s.prompts.decisions <- command.host_key_id
							s.state = ServerSnapshot{...s.state, host_key: RemoteHostKey{}, message: '指纹已确认，正在认证…'}
							s.deadline = time.ticks() + 15000
						}
					}
					.disconnect { s.close() }
					.inspect { s.inspect() or { failure = err.msg() } }
					.prepare_deploy { s.prepare_application(command) or { failure=err.msg() } }
					.deploy { s.deploy_application(command) or { failure=err.msg() } }
					.discard_deploy { s.discard_deployment() or { failure=err.msg() } }
					.upgrade { s.upgrade(command) or { failure = err.msg() } }
					.install {
						s.install_release(command.archive, command.release_tag) or { failure = err.msg() }
						if failure == '' && command.initialize_environment && s.state.projects.len == 0 { s.initialize_environment() or {failure = err.msg()} }
					}
					.create { s.create(command) or { failure = err.msg() } }
					.start { s.start_project(command) or { failure = err.msg() } }
					.shutdown {}
				}
				if failure != '' { s.state = ServerSnapshot{...s.state, server_id: s.server.id, error: true, busy: false, message: failure} }
				if command.action in [.prepare_deploy, .deploy] {
					s.state = ServerSnapshot{...s.state, component_result:OperationResult{sequence:sequence, action:if command.action == .prepare_deploy {'preview'} else {'install'}, target:command.project_id, preview_id:s.state.deployment_preview.id, message:if failure != '' {failure} else {s.state.message}, error:failure != ''}}
				}
				if command.action in [.install, .create, .upgrade] {
					s.state = ServerSnapshot{...s.state, runtime_result:OperationResult{sequence:sequence, action:command.action.str(), target:command.project_id, message:if failure != '' {failure} else {s.state.message}, error:failure != ''}}
				}
				s.state = ServerSnapshot{...s.state, sequence: sequence, busy: if command.action in [.connect, .trust] { s.state.busy } else { false }}
			}
			else {}
		}
		mut snapshots := map[string]ServerSnapshot{}
		for id, mut session in sessions {
			session.tick()
			session.tick_mcp_connect()
			snapshots[id] = session.session_snapshot(id)
		}
		// Local/global MCP operations retain their own state.
		snapshots[''] = global_session.session_snapshot('')
		foreground := snapshots[selected]
		select { w.snapshots <- ServerSnapshot{...foreground, sessions: snapshots} {} else {} }
		time.sleep(80 * time.millisecond)
	}
}

fn parse_remote_runtimes(records []string, root string) ![]RemoteRuntime {
	mut runtimes := []RemoteRuntime{}
	for line in records {
		parts := line.split(':')
		if parts.len != 4 || !remote_runtime_id_valid(parts[1]) || runtimes.any(it.id == parts[1]) || runtimes.len >= 65 { return error('远端运行包目录无效，请检查后刷新。') }
		version := runtime_version_text(base64.decode_str(parts[2]))!
		tag := base64.decode_str(parts[3])
		if tag != '' { normalize_runtime_tag(tag)! }
		runtimes << RemoteRuntime{id: parts[1], version: version, release_tag: tag, path: root + if parts[1] == 'legacy' { '/runtime' } else { '/runtimes/' + parts[1] }}
	}
	return runtimes
}

fn select_remote_runtime(runtimes []RemoteRuntime, selected string) !RemoteRuntime {
	if selected == '' && runtimes.len == 1 { return runtimes[0] }
	for runtime in runtimes { if runtime.id == selected { return runtime } }
	return error('请选择服务器上已安装的运行包版本。')
}

fn (s &ServerSession) session_reference() string {
 $if windows { return s.windows_ticket } $else { return s.directory + '/control' }
}
fn (s &ServerSession) session_available() bool {
 $if windows { return windows_session_alive(s.windows_ticket) } $else { return os.exists(s.directory + '/control') }
}
fn (s &ServerSession) transport_ready() bool {
 $if windows { return s.windows_ready() } $else { return os.exists(s.directory + '/control') }
}
fn ssh_control_exists(reference string) bool {
 $if windows { return windows_session_alive(reference) } $else { return os.exists(reference) }
}

fn (mut s ServerSession) initialize_environment() ! {
    // Bind only a fresh environment; installing/upgrading a runtime never changes
    // the configuration or binding of any existing environment.
    if s.state.projects.len != 0 || s.state.runtimes.len == 0 { return }
    runtime := s.state.runtimes[0]
    version := s.shell(shell_quote(runtime.path + '/vhttpd') + ' --workbench-component-version', 8000)!
    if version.trim_space() !in ['1','2','3','4'] { return error('运行包已安装；初始化基础环境需要支持独立应用的新运行包。') }
    port := s.shell("python3 -c 'import socket; s=socket.socket(); s.bind((\"127.0.0.1\",0)); print(s.getsockname()[1])'", 5000)!.trim_space().int()
    s.create(ServerCommand{name: 'default', template: 'environment', admin_port: port, runtime_id: runtime.id})!
}
