module host

import json2 as json
import os

// Load local runtime variables before starting workers. Existing process
// variables override the saved values, and managed processes inherit them.
pub fn load_local_runtime_environment(data_dir string) ! {
	path := os.join_path(data_dir, 'runtime-environment.json')
	if !os.exists(path) { return }
	raw := os.read_file(path) or { return error('无法读取工作台本地凭据 runtime-environment.json。') }
	values := json.decode[map[string]string](raw) or {
		return error('工作台本地凭据 runtime-environment.json 必须是字符串键值的 JSON 对象。')
	}
	for name, value in values {
		if name == '' || (!name[0].is_letter() && name[0] != `_`)
			|| !name.bytes().all(it.is_alnum() || it == `_`) || value.bytes().contains(u8(0)) {
			return error('工作台本地凭据 runtime-environment.json 含无效的环境变量。')
		}
	}
	for name, value in values {
		if os.getenv_opt(name) == none && os.setenv(name, value, false) != 0 {
			return error('工作台无法加载本地环境变量。')
		}
	}
}
