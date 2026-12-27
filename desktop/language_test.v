module main

import application_logs
import devmcp
import host
import l10n
import os
import ui

fn test_language_switch_changes_presentation_without_mutating_model_data() ! {
	previous := workbench_language
	defer { workbench_language = previous }
	root := ui.screen(workbench_colors.paper, [
		label('project_label', '运行环境', 0, 0, 180, 14, workbench_colors.muted),
		label('workspace_title', '运行环境', 0, 40, 180, 14, workbench_colors.ink),
		input('new_name', '运行环境', '项目名称', 0, 80, 300, true),
		workspace_text('workspace_logs', '运行环境\n配置已生效', 130, 300, 100),
		ui.dropdown('server_upgrade_environment', '运行环境', ['运行环境', '日志'], ui.rect(0, 240, 300, 36), ui.BoxStyle{}, ui.TextStyle{}),
	])
	workbench_language = 'en'
	english := localize_element(root)
	assert english.children[0].text == 'Environments'
	assert english.children[1].text == '运行环境'
	assert english.children[2].text == '运行环境'
	assert english.children[2].accessibility_label == 'Project name'
	assert english.children[3].text == '运行环境\n配置已生效'
	assert english.children[4].text == '运行环境'
	assert english.children[4].menu == root.children[4].menu
	workbench_language = 'zh-CN'
	assert localize_element(root) == root
}

fn language_menu_item(menus []ui.Menu, action string) ui.MenuItem {
	for menu in menus {
		if item := menu_find(menu.items, 'menu:' + action) { return item }
	}
	panic('missing menu action: ' + action)
}

fn test_localized_menu_keeps_action_ids_targets_and_language_choices() {
	previous := workbench_language
	defer { workbench_language = previous }
	app := Workshop{ projects: [host.Project{ name: '运行环境', config_path: '/tmp/example.toml' }] }
	workbench_language = 'en'
	menus := app.workbench_menus(ui.screen(workbench_colors.paper, []))
	assert menus[0].title == 'File'
	assert menus[2].title == 'Environments'
	assert language_menu_item(menus, 'edit_copy').title == 'Copy'
	assert language_menu_item(menus, 'start').title == 'Start environment'
	assert language_menu_item(menus, 'project_0').title == '运行环境'
	assert language_menu_item(menus, 'language:auto').title == 'Follow system'
	assert language_menu_item(menus, 'language:zh-CN').title == '简体中文'
	assert language_menu_item(menus, 'language:en').title == 'English'
	assert localize_menu_item(ui.MenuItem{ id: 'menu:remote_select_x', title: '运行环境' }).title == '运行环境'
	assert localize_menu_item(ui.MenuItem{ id: 'menu:environment:x', title: '远端 · 文件' }).title == 'Remote · 文件'
	assert localize_menu_item(ui.MenuItem{ id: 'menu:environment:profile:x', title: 'SSH · 文件' }).title == 'SSH · 文件'
}

fn test_language_change_persists_without_replacing_connection_or_form_state() ! {
	previous_language := workbench_language
	previous_preference := workbench_language_preference
	previous_file := workbench_language_file
	previous_system := workbench_system_language
	mut app := unsafe { workshop }
	saved_remote := app.remote_snapshot
	saved_name := app.new_name
	root := os.join_path(os.temp_dir(), 'vhttpd-ui-language-' + os.getpid().str())
	defer {
		workbench_language = previous_language
		workbench_language_preference = previous_preference
		workbench_language_file = previous_file
		workbench_system_language = previous_system
		app.remote_snapshot = saved_remote
		app.new_name = saved_name
		os.rmdir_all(root) or {}
	}
	app.remote_snapshot = host.RemoteSnapshot{ profile_id: 'bodytest', connected: true, instance: host.RemoteInstance{ version: '0.1.0', ready: true } }
	app.new_name = '中文 draft'
	before := app.remote_snapshot
	workbench_language_file = os.join_path(root, 'language.json')
	workbench_system_language = 'zh-CN'
	choose_language('en')
	assert workbench_language == 'en'
	assert l10n.load_preferences(workbench_language_file)!.language == 'en'
	assert app.remote_snapshot == before
	assert app.new_name == '中文 draft'
	choose_language('auto')
	assert workbench_language == 'zh-CN'
	assert l10n.load_preferences(workbench_language_file)!.language == 'auto'
	assert app.remote_snapshot == before
	assert app.new_name == '中文 draft'
}

fn test_empty_log_hints_translate_but_application_messages_stay_original() {
 previous := workbench_language
 defer {workbench_language = previous}
 workbench_language='en'
 unknown := host.RuntimeWorkspace{}
 assert application_log_lines(unknown,'app','application')[0].starts_with('App logs have not loaded')
 data := host.RuntimeWorkspace{application_logs:{'app':application_logs.Snapshot{records:[application_logs.Record{app_id:'app',source:'console',level:'info',message:'运行环境'}]}}}
 assert application_log_lines(data,'app','stdout')[0].ends_with('运行环境')
 assert application_log_lines(data,'app','runtime')==['No logs from this source for this app.']
}

fn test_configuration_preview_translates_wording_but_preserves_values_and_actions() {
 previous := workbench_language
 defer {workbench_language=previous}
 workbench_language='en'
 mut app:=Workshop{projects:[host.Project{name:'运行环境',config_path:'/tmp/config.toml'}],snapshot:host.Snapshot{phase:.stopped,rollback_preview:host.RollbackPreview{id:'preview',message:'回滚预览已生成，尚未修改项目文件。',fields:[host.ConfigFieldDiff{kind:'Pipeline',component:'main',field:'label',before:'运行环境',after:'配置已生效',change:'修改'}]}}}
 rows:=config_rollback_view(&app,708)
 details:=rows.filter(it.id=='rollback_details')[0].text
 assert details.contains('Rollback preview generated')
 before := rows.filter(it.id=='rollback_config_fields_before')[0]
 after := rows.filter(it.id=='rollback_config_fields_after')[0]
 assert before.accessibility_label.trim_space() == 'Current:'
 assert after.accessibility_label.trim_space() == 'Restore to:'
 assert before.children.last().children[0].text.contains('\n运行环境')
 assert after.children.last().children[0].text.contains('\n配置已生效')
 app.snapshot=host.Snapshot{phase:.stopped,message:'配置文件已恢复，整项目校验通过；启动后自动检查生效。'}
 root:=ui.screen(workbench_colors.paper,config_rollback_view(&app,708))
 assert menu_button_enabled(root,'start')
}

fn test_about_text_uses_selected_language_and_desktop_release_metadata() {
 previous:=workbench_language
 defer {workbench_language=previous}
 app:=Workshop{runtime_info:host.RuntimeInfo{ready:true,version:'0.9.1'}}
 workbench_language='en'
 english:=app.workbench_about_text()
 assert english.split_into_lines().len == 5
 assert english.starts_with('vhttpd workbench ' + desktop_version + '\nReleased on ')
 assert english.contains('vhttpd.dev\nPowered by vlang & ui\n© Bullsoft.org')
 assert !english.contains('vhttpd 0.9.1')
 workbench_language='zh-CN'
 assert app.workbench_about_text().contains('发布于 ' + desktop_release_date())
}

fn test_empty_application_picker_keeps_a_localized_disabled_placeholder() ! {
	previous:=workbench_language
	defer {workbench_language=previous}
	app:=Workshop{ development_service: &devmcp.Service{} }
	for language,expected in {'en':'Select an app to publish','zh-CN':'选择 Relay 发布应用'} {
		workbench_language=language
		rows:=development_mcp_view(app,708)
		picker:=language_test_element(rows, 'mcp_application')!
		assert picker.text==expected
		assert picker.menu.map(it.title)==[expected]
		assert !picker.enabled
		assert app.development_application==''
	}
}

fn test_message_box_configs_localize_button_titles_and_warning_style() {
	previous := workbench_language
	defer { workbench_language = previous }
	workbench_language = 'zh-CN'
	zh_alert := ui_alert_config('操作完成', '已保存')
	assert zh_alert.style == .info
	assert zh_alert.buttons == .ok
	assert zh_alert.button_titles == ['好']
	zh_warn := ui_confirm_config('强制停止', '确认停止', '强制停止', true)
	assert zh_warn.style == .warning
	assert zh_warn.buttons == .ok_cancel
	assert zh_warn.button_titles == ['强制停止', '取消']
	zh_default := ui_confirm_config('确认', '内容', '', false)
	assert zh_default.style == .question
	assert zh_default.button_titles == ['继续', '取消']

	workbench_language = 'en'
	en_alert := ui_alert_config('操作完成', '已保存')
	assert en_alert.button_titles == ['OK']
	en_warn := ui_confirm_config('强制停止', '确认停止', '强制停止', true)
	assert en_warn.style == .warning
	assert en_warn.button_titles == ['Force stop', 'Cancel']
	for label, expected in {
		'移除': 'Remove',
		'卸载': 'Uninstall',
		'删除': 'Delete',
		'轮换': 'Rotate',
		'切换版本': 'Switch version',
		'发布': 'Release',
		'回滚': 'Rollback',
		'部署并重启': 'Deploy and restart',
		'部署': 'Deploy',
		'迁移': 'Migrate',
		'更新': 'Update',
		'安装': 'Install',
		'导入': 'Import',
		'绑定': 'Bind',
		'允许': 'Allow',
		'开启': 'Enable',
		'授权': 'Authorize',
		'重启': 'Restart',
		'继续': 'Continue',
	} {
		cfg := ui_confirm_config('确认', '内容', label, false)
		assert cfg.button_titles == [expected, 'Cancel'], label
	}
}

fn language_test_element(elements []ui.Element, id string) !ui.Element {
 for element in elements {
  if element.id == id { return element }
  if element.children.len > 0 {
   found := language_test_element(element.children, id) or { continue }
   return found
  }
 }
 return error('missing language test element: ' + id)
}
