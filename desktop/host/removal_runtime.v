module host

import os
import encoding.base64
import json2 as json

pub struct InstalledRuntime {
pub:
	id   string
	path string
}

pub fn installed_local_runtimes() ![]InstalledRuntime {
	root := os.join_path(workbench_data_dir(), 'runtimes')
	if !os.exists(root) { return []InstalledRuntime{} }
	if os.is_link(root) || os.real_path(root) != root {
		return error('运行包库路径无效。')
	}
	mut items := []InstalledRuntime{}
	for name in os.ls(root)! {
		if name.starts_with('.') { continue }
		path := os.join_path(root, name)
		binary := os.join_path(path, runtime_binary_name())
		if os.is_link(path) || !os.is_dir(path) || os.is_link(binary) || !os.is_file(binary) {
			continue
		}
		items << InstalledRuntime{ id: name, path: binary }
	}
	return items
}

fn runtime_binary_name() string {
	return $if windows { 'vhttpd.exe' } $else { 'vhttpd' }
}

fn local_runtime_in_use(path string) !bool {
	$if windows {
		// A process whose executable cannot be inspected is conservatively in use.
		script := '\$ErrorActionPreference="Stop"; \$target=[System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String("' + base64.encode_str(path) + '")); \$used=\$false; \$unknown=\$false; Get-Process -Name vhttpd -ErrorAction SilentlyContinue | ForEach-Object { if (!\$_.Path) {\$unknown=\$true} elseif (\$_.Path -eq \$target) {\$used=\$true} }; if(\$used){"used"}elseif(\$unknown){"unknown"}else{"unused"}'
		value := RuntimeJob{}.command(windows_runtime_tool('WindowsPowerShell\\v1.0\\powershell.exe'),
			['-NoProfile', '-NonInteractive', '-Command', script], 5000) or {
			return error('无法检查 Windows 上的 vhttpd 进程，旧运行包未移除。' + err.msg())
		}
		if value == 'unknown' {
			return error('有 vhttpd 进程的路径无法读取（可能是由其他账号或服务启动），旧运行包未移除。')
		}
		if value !in ['used', 'unused'] {
			return error('无法确认进程使用情况，未删除运行包。')
		}
		return value == 'used'
	} $else $if macos {
		script := '/usr/sbin/lsof -t -- ' + shell_quote(path) + ' >/dev/null 2>&1; result=$?; if [ "$result" = 0 ]; then echo used; elif [ "$result" = 1 ]; then echo unused; else exit 2; fi'
		value := RuntimeJob{}.command('/bin/sh', ['-c', script], 5000)!
		if value !in ['used', 'unused'] {
			return error('无法确认进程使用情况，未删除运行包。')
		}
		return value == 'used'
	} $else {
		for id in os.ls('/proc')! {
			if !id.bytes().all(it.is_digit()) || id == '' { continue }
			exe := '/proc/' + id + '/exe'
			target := os.readlink(exe) or { continue }
			if target.trim_string_right(' (deleted)') == path { return true }
		}
		return false
	}
}

fn (mut m Manager) remove_runtime(id string, executable string, development_root string) ! {
	if !isnil(m.process) || m.phase in [.starting, .stopping] {
		return error('请先停止本机运行环境，再整理运行包。')
	}
	matches := installed_local_runtimes()!.filter(it.id == id)
	if matches.len != 1 { return error('运行包已变化，请刷新后重试。') }
	package := matches[0]
	selected := selected_runtime(executable, development_root)!
	if os.real_path(selected) == os.real_path(package.path) {
		return error('此版本是本机默认运行包，请先切换默认版本。')
	}
	if local_runtime_in_use(package.path)! {
		return error('此版本仍被进程使用，未删除。')
	}
	root := os.join_path(workbench_data_dir(), 'removed-runtimes')
	os.mkdir_all(root, mode: 0o700) or {
		return error('无法创建运行包归档目录，旧运行包仍在版本库中。' + err.msg())
	}
	if os.is_link(root) { return error('运行包归档目录无效。') }
	destination := os.join_path(root, id + '-' + new_remote_id()!)
	move_runtime_directory(os.dir(package.path), destination) or {
		return error('旧运行包未移除，仍在版本库中。' + err.msg())
	}
	m.message = '运行包已从版本库移除并归档：' + destination
}

fn (mut s ServerSession) remove_runtime(command ServerCommand) ! {
	s.inspect()!
	if s.state.upgrades.any(!it.finished()) || s.state.deployments.any(!it.finished()) {
		return error('请等待升级或部署完成。')
	}
	runtime := select_remote_runtime(s.state.runtimes, command.runtime_id)!
	if s.state.projects.any(it.runtime_id == runtime.id) {
		return error('此版本仍被运行环境使用，未删除。')
	}
	body := json.encode({
		'id': runtime.id
	})
	script := $embed_file('remote_scripts/remove_runtime.py').to_string()
	raw := s.shell('printf %s ' + shell_quote(base64.encode_str(body)) + ' | base64 -d | python3 -c ' + shell_quote(script), 15000) or { return error('运行包仍被使用或归档检查失败，未确认删除；请刷新。') }
	result := json.decode[map[string]json.Any](raw)!
	destination := (result['archive'] or { json.Any('') }).str()
	if destination == '' { return error('未确认运行包归档结果。') }
	s.inspect()!
	s.state = ServerSnapshot{ ...s.state, message: '远端运行包已从版本库移除并归档：' + destination }
}
