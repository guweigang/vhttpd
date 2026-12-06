module host

import admin_state_store
import app_bundle
import app_meta
import os
import toml
import json2 as json

// Change only the top-level include assignment. All unrelated source bytes,
// shared resources and application files remain untouched.
fn remove_include_entries(text string, removed []string) !string {
	doc := toml.parse_text(text)!
	includes := doc.value('include').array().map(it.string())
	kept := includes.filter(it !in removed)
	if kept == includes { return text }
	lines := text.split('\n')
	mut offset := 0
	for i, line in lines {
		trimmed := line.trim_space()
		if trimmed.starts_with('[') { break }
		if trimmed.contains('=') && trimmed.all_before('=').trim_space() in ['include', '"include"',
			"'include'"] {
			mut end := offset
			for j in i .. lines.len {
				end += lines[j].len + 1
				stop := if end > text.len { text.len } else { end }
				part := toml.parse_text(text[offset..stop]) or { continue }
				if part.value_opt('include') != none {
					return text[..offset] + 'include = ' + json.encode(kept) + '\n' + text[stop..]
				}
			}
			return error('include 格式暂不支持安全卸载，请在 Admin UI 编辑。')
		}
		offset += line.len + 1
	}
	return error('未找到可安全修改的 include 声明。')
}

fn uninstall_changes(root string, sources map[string]string, identity app_bundle.ApplicationIdentity) ![]admin_state_store.ConfigFileChange {
	if !app_meta.valid_id(identity.installation_id) || !app_bundle.valid_component_id(identity.component) || !app_bundle.safe_path(identity.entry) {
		return error('应用缺少独立安装身份，请先迁移旧安装身份。')
	}
	prefix := os.join_path(os.dir(root), 'apps', identity.component) + os.path_separator
	entry := os.norm_path(prefix + identity.entry)
	mut changes := []admin_state_store.ConfigFileChange{}
	mut found := false
	for path, text in sources {
		if os.norm_path(path).starts_with(prefix) { continue }
		doc := toml.parse_text(text)!
		mut removed := []string{}
		for include in doc.value('include').array() {
			name := include.string()
			target := os.norm_path(os.join_path(os.dir(path), name))
			if target == entry { found = true }
			if target.starts_with(prefix) { removed << name }
		}
		if removed.len > 0 {
			changes << admin_state_store.ConfigFileChange{ path: path, original: text, value: remove_include_entries(text, removed)! }
		}
	}
	if !found || changes.len == 0 {
		return error('未找到此安装身份的 include 绑定，未修改配置。')
	}
	return changes
}
