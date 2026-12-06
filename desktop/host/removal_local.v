module host

import app_bundle
import config
import crypto.sha256
import json2 as json
import net
import os
import time

fn (mut m Manager) uninstall_application(id string, installation string, binary string) ! {
	if m.phase in [.starting, .stopping] { return error('请等待运行环境操作完成。') }
	workspace := configured_workspace(m.project.config_path)
	matches := workspace.applications.filter(it.id == id && it.identity.installation_id == installation && it.identity_error == '')
	if matches.len != 1 { return error('应用身份已变化，请刷新后重试。') }
	identity := matches[0].identity
	record := app_bundle.read_installation(os.dir(m.project.config_path), identity.component)!
	if record.id != installation { return error('安装身份已变化，未卸载应用。') }
	mut sources := map[string]string{}
	for source in config.runtime_config_sources(m.project.config_path)! {
		sources[source.path] = os.read_file(source.path)!
	}
	changes := uninstall_changes(m.project.config_path, sources, identity)!
	mut overrides := map[string]string{}
	for change in changes { overrides[change.path] = change.value }
	config.load_runtime_plan_with_overrides(m.project.config_path, overrides) or { return error('其他路由或应用仍依赖此应用，整项目校验失败，未卸载。') }
	lock_dir := os.join_path(os.dir(m.project.config_path), '.desktop-runtime-lock')
	os.mkdir(lock_dir, mode: 0o700) or { return error('运行环境正在执行其他操作，请稍后重试。') }
	defer { os.rmdir(lock_dir) or {} }
	was_running := !isnil(m.process)
	if was_running {
		m.refresh_config_status()
		if m.config_status.state != .effective {
			return error('请先让现有配置全部生效，再卸载应用。')
		}
	} else {
		info := inspect_project(m.project)!
		mut guard := net.listen_tcp(.ip, '${url_host(info.admin_host)}:${info.admin_port}') or { return error('此环境仍由其他进程运行，请先停止。') }
		guard.close()!
	}
	backup := os.join_path(os.dir(m.project.config_path), '.desktop-uninstalls', new_remote_id()!)
	os.mkdir_all(backup, mode: 0o700)!
	write_project_contents(create_project_file(os.join_path(backup, 'restore.json'))!, json.encode(changes))!
	if was_running { m.installation_stop()! }
	project := m.project
	mut failure := ''
	for path, before in sources {
		now := os.read_file(path) or {
			failure = '配置来源无法读取，未继续卸载。'
			break
		}
		if os.is_link(path) || now != before {
			failure = '预检后配置被修改，未继续卸载。'
			break
		}
	}
	mut written := []int{}
	if failure == '' {
		for i, change in changes {
			component_write(change.path, change.value.bytes(), int(os.stat(change.path)!.mode & 0o777)) or {
				failure = err.msg()
				break
			}
			written << i
		}
	}
	if failure == '' && was_running {
		m.start(project, binary) or { failure = err.msg() }
		if failure == '' { m.installation_ready() or { failure = err.msg() } }
	}
	if failure != '' {
		if !isnil(m.process) { m.installation_stop()! }
		for i in written {
			change := changes[i]
			if sha256.hexhash(os.read_file(change.path)!) != sha256.hexhash(change.value) {
				return error('配置被外部修改，已停止恢复。备份：' + backup)
			}
			component_write(change.path, change.original.bytes(), int(os.stat(change.path)!.mode & 0o777))!
		}
		if was_running {
			m.start(project, binary)!
			m.installation_ready()!
		}
		return error('卸载失败，原配置已恢复：' + failure)
	}
	m.configured_workspace = configured_workspace(project.config_path)
	m.workspace = m.configured_workspace
	m.workspace_next_probe = 0
	m.message = '应用已卸载；源码、数据和日志保留在原目录。恢复配置备份：' + backup
}

fn (mut m Manager) remove_environment(registry string, path string) ! {
	if m.project.config_path != path || m.phase in [.starting, .stopping] {
		return error('运行环境选择已变化或正在操作。')
	}
	projects := load_projects(registry, [])!
	if projects.filter(it.config_path == path).len != 1 {
		return error('登记已变化，请刷新后重试。')
	}
	if !isnil(m.process) { m.installation_stop()! }
	// Removing a registration never needs a valid config. Keep a known port
	// guard when available, but do not trap stale/missing entries in the list.
	mut config_unreadable := false
	info := inspect_project(m.project) or {
		config_unreadable = true
		m.info
	}
	if info.admin_port > 0 {
		mut guard := net.listen_tcp(.ip, '${url_host(info.admin_host)}:${info.admin_port}') or { return error('运行环境仍由其他进程运行，未移除。') }
		defer { guard.close() or {} }
		save_projects(registry, projects.filter(it.config_path != path))!
	} else {
		save_projects(registry, projects.filter(it.config_path != path))!
	}
	m.token = ''
	m.project = Project{}
	m.info = ProjectInfo{}
	m.workspace = RuntimeWorkspace{}
	m.configured_workspace = RuntimeWorkspace{}
	m.message = if config_unreadable {
		'失效的运行环境登记已移除。配置无法读取，现有文件未修改；不属于工作台管理的进程不会被停止。'
	} else {
		'运行环境已移出工作台。配置、应用和数据仍保留，可通过导入恢复：' + os.dir(path)
	}
	m.phase = .stopped
	m.workspace_next_probe = time.ticks() + 3000
}
