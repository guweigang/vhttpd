module host

import os
import time

#include <stdio.h>
#include <signal.h>
#include <fcntl.h>
#include <sys/file.h>

fn C.renamex_np(&char, &char, u32) int
fn C.kill(int, int) int

const workbench_app_name = 'vhttpd-workbench.app'
const workbench_update_prefix = '.workbench-update-'

pub fn workbench_update_target(executable string) string {
	binary := os.real_path(executable)
	macos := os.dir(binary)
	contents := os.dir(macos)
	bundle := os.dir(contents)
	if os.file_name(binary) != 'vhttpd-workbench' || os.file_name(macos) != 'MacOS'
		|| os.file_name(contents) != 'Contents' || !bundle.ends_with('.app')
		|| !os.is_file(os.join_path(contents, 'Info.plist')) {
		return ''
	}
	return bundle
}

pub fn prepare_workbench_install(update DesktopUpdate, target string, job RuntimeJob) !string {
	stage := os.join_path(os.dir(target), workbench_update_prefix + new_remote_id()!)
	os.mkdir(stage, mode: 0o700) or {
		return error('无法写入 Workbench 安装目录，请从 GitHub 下载后手动安装。')
	}
	mut ready := false
	defer { if !ready { os.rmdir_all(stage) or {} } }
	archive := download_workbench_update(update, stage, job)!
	unpack_workbench_update(archive, stage, update.version, job)!
	os.rm(archive)!
	ready = true
	return stage
}

fn unpack_workbench_update(archive string, stage string, version string, job RuntimeJob) ! {
	job.stage('正在解压并验证 Workbench 应用…')
	names := job.command('/usr/bin/unzip', ['-Z1', archive], 30000)!
	details := job.command('/usr/bin/unzip', ['-Z', '-l', archive], 30000)!
	validate_archive_listing(names, details)!
	job.command('/usr/bin/ditto', ['-x', '-k', archive, stage], 60000)!
	bundle := os.join_path(stage, workbench_app_name)
	job.command('/usr/bin/codesign', ['--verify', '--deep', '--strict', bundle], 30000) or {
		return error('Workbench 应用签名校验失败。')
	}
	plist := os.join_path(bundle, 'Contents', 'Info.plist')
	id := job.command('/usr/bin/plutil', ['-extract', 'CFBundleIdentifier', 'raw', '-o', '-', plist], 5000)!
	release := job.command('/usr/bin/plutil', ['-extract', 'VHTTPDReleaseVersion', 'raw', '-o', '-', plist], 5000)!
	if id.trim_space() != 'io.vhttpd.workbench.prototype' || release.trim_space() != version {
		return error('Workbench 安装包的应用标识或版本不匹配。')
	}
	binary := os.join_path(bundle, 'Contents', 'MacOS', 'vhttpd-workbench')
	if job.command(binary, ['--version'], 5000)!.trim_space() != 'vhttpd workbench ' + version {
		return error('Workbench 安装包的应用标识或版本不匹配。')
	}
}

pub fn launch_workbench_installer(stage string) ! {
	binary := os.executable()
	target := workbench_update_target(binary)
	original := os.lstat(target)!
	mut child := os.new_process(binary)
	child.set_args(['--apply-workbench-update', stage, os.getpid().str(), original.inode.str()])
	child.use_pgroup = true
	child.run()
	if child.pid <= 0 || child.status != .running {
		return error('无法启动 Workbench 更新程序。')
	}
	child.close()
}

pub fn apply_workbench_install(stage string, parent int, inode u64) ! {
	executable := os.executable()
	target := workbench_update_target(executable)
	if target == '' || parent <= 1 || os.dir(stage) != os.dir(target)
		|| !os.file_name(stage).starts_with(workbench_update_prefix) || os.real_path(stage) != stage {
		return error('Workbench 更新目录无效。')
	}
	candidate := os.join_path(stage, workbench_app_name)
	mut keep_backup := false
	defer { if !keep_backup { os.rmdir_all(stage) or {} } }
	fd := C.open(executable.str, C.O_RDONLY | C.O_CLOEXEC)
	if fd < 0 { return error('无法读取当前 Workbench 应用包。') }
	defer { os.fd_close(fd) }
	if C.flock(fd, C.LOCK_EX | C.LOCK_NB) != 0 {
		return error('另一项 Workbench 更新正在安装。')
	}
	deadline := time.ticks() + 300000
	for C.kill(parent, 0) == 0 {
		if time.ticks() >= deadline { return error('Workbench 未退出，更新未安装。') }
		time.sleep(100 * time.millisecond)
	}
	job := RuntimeJob{}
	mut reopened := false
	defer {
		if !reopened && !keep_backup {
			job.command('/usr/bin/open', ['-a', target], 10000) or {}
		}
	}
	job.command('/usr/bin/codesign', ['--verify', '--deep', '--strict', candidate], 30000) or {
		return error('Workbench 应用签名校验失败。')
	}
	if os.lstat(target)!.inode != inode {
		return error('Workbench 安装位置已发生变化，请重新检查更新。')
	}
	exchange_workbench_bundles(target, candidate)!
	keep_backup = true
	job.command('/usr/bin/open', ['-a', target], 10000) or {
		exchange_workbench_bundles(target, candidate) or {
			return error('无法恢复旧版 Workbench。旧版应用包位于：' + candidate)
		}
		keep_backup = false
		return error('无法打开新版 Workbench，已恢复旧版。')
	}
	keep_backup = false
	reopened = true
}

fn exchange_workbench_bundles(target string, candidate string) ! {
	// RENAME_SWAP exchanges both directory entries atomically on the same volume.
	if C.renamex_np(target.str, candidate.str, 2) != 0 {
		return error('无法替换 Workbench 应用包，请检查安装目录权限。')
	}
}

pub fn report_workbench_install_error(message string) {
	eprintln(message)
	job := RuntimeJob{}
	job.command('/usr/bin/osascript', ['-e', 'on run argv', '-e',
		'display alert "Workbench" message (item 1 of argv) as critical', '-e', 'end run', '--', message], 60000) or {}
}
