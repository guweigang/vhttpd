module host

import app_bundle
import json2 as json
import os

const frontend_build_entry = '.desktop-frontend-build.mjs'
const frontend_build_config = '.desktop-frontend-build.json'

struct FrontendBuildConfig {
	command []string
	cwd     string = '.'
	outputs []string
}

pub fn has_frontend_build(root string) bool {
	return root != '' && (os.exists(os.join_path(root, frontend_build_config))
		|| os.is_link(os.join_path(root, frontend_build_config))
		|| os.is_file(os.join_path(root, frontend_build_entry)))
}

fn read_frontend_build(root string) !FrontendBuildConfig {
	path := os.join_path(root, frontend_build_config)
	if !os.exists(path) && !os.is_link(path) {
		entry := os.join_path(root, frontend_build_entry)
		if os.is_link(entry) || !os.is_file(entry) {
			return error('未找到可用的前端构建配置。')
		}
		return FrontendBuildConfig{command: ['vjsx', '--runtime', 'node', '--module', entry]}
	}
	if !os.is_file(path) || os.is_link(path) || os.file_size(path) > 32768 {
		return error('前端构建配置必须是应用目录中的普通 JSON 文件。')
	}
	config := json.decode[FrontendBuildConfig](os.read_file(path)!) or {
		return error('无法读取前端构建配置。请检查 ' + frontend_build_config)
	}
	if config.command.len == 0 || config.command[0].trim_space() == ''
		|| config.command.any(it.contains('\x00')) {
		return error('前端构建配置的 command 必须包含可执行程序和参数。')
	}
	for output in config.outputs {
		if !app_bundle.safe_path(output) || output.contains(':')
			|| output.split('/').any(it in ['node_modules', 'bin', '.ok', '.vhttpd-installation.json']) {
			return error('前端产物路径必须指向可部署的应用文件。\n' + output)
		}
	}
	return config
}

fn frontend_build_executable(program string, directory string, search_paths []string) !string {
	candidates := if os.is_abs_path(program) {
		[program]
	} else if program.contains_any('/\\') {
		[os.join_path(directory, program)]
	} else {
		search_paths.map(os.join_path(it, program))
	}
	for name in candidates {
		candidate := os.find_abs_path_of_executable(name) or { continue }
		if os.is_file(candidate) && os.is_executable(candidate) { return candidate }
	}
	return error('未找到前端构建程序。请检查项目配置和 PATH。\n' + program)
}

fn prepare_application_frontend(source Project, build bool, job RuntimeJob) ! {
	if !build && !has_frontend_build(source.workdir) { return }
	root := os.real_path(source.workdir)
	config := read_frontend_build(root)!
	if build {
		directory := if config.cwd == '.' { root } else {
			if config.cwd.contains(':') { return error('前端构建目录必须位于应用目录内。') }
			app_bundle.safe_target(root, config.cwd) or {
				return error('前端构建目录必须位于应用目录内。')
			}
		}
		if !os.is_dir(directory) { return error('前端构建目录不存在。\n' + config.cwd) }

		mut environment := os.environ()
		mut search_paths := os.getenv('PATH').split(os.path_delimiter).filter(os.is_abs_path(it))
		// GUI launchers can supply a shorter PATH than a terminal.
		search_paths << os.join_path(os.home_dir(), '.local', 'bin')
		$if macos {
			search_paths << ['/opt/homebrew/bin', '/usr/local/bin']
		}
		$if windows {
			for key in environment.keys().filter(it != 'PATH' && it.to_upper() == 'PATH') {
				environment.delete(key)
			}
		}
		environment['PATH'] = search_paths.join(os.path_delimiter)
		binary := frontend_build_executable(config.command[0], directory, search_paths)!
		job.command_in_folder(binary, config.command[1..], 120000, environment, directory) or {
			return error('前端构建失败。\n' + err.msg())
		}
	}
	for output in config.outputs {
		path := app_bundle.safe_target(root, output) or {
			return error('无法读取前端产物。\n' + output)
		}
		if !os.is_file(path) {
			return error('缺少前端产物，请先构建后再预览。\n' + output)
		}
	}
}
