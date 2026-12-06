module main

import host
import ui2

fn test_update_page_aligns_back_at_right_with_room_for_loading() ! {
	mut app := unsafe { workshop }
	saved := *app
	defer { unsafe { *app = saved } }
	unsafe { *app = Workshop{desktop_update_open: true, desktop_update_busy: true} }
	root := build_window_content()
	ui2.validate_element_tree(root)!
	back := root.children.filter(it.id == 'desktop_update_back_container')[0]
	loading := root.children.filter(it.id == 'desktop_update_loading')[0]
	settings := root.children.filter(it.id == 'desktop_update_settings')[0]
	assert back.frame.x + back.frame.width == settings.frame.width - 16
	assert loading.frame.x + loading.frame.width < back.frame.x
	assert focus_targets(root)[0].id == 'desktop_update_back'
}

fn test_workbench_update_exposes_download_and_verification_stages() {
	mut app := Workshop{
		desktop_update_busy: true
		desktop_update_downloading: true
	}
	assert app.desktop_update_status() == ui_text('正在下载 Workbench 安装包…')
	app.desktop_update_job.progress <- '正在校验 SHA256…'
	app.poll_desktop_update()
	assert app.update_settings_config().pages[0].groups[0].items[0].description == ui_text('正在校验 SHA256…')
	app.desktop_update_results <- DesktopUpdateResult{download_error: 'Checksum mismatch'}
	app.poll_desktop_update()
	assert !app.desktop_update_busy
	assert !app.desktop_update_downloading
	assert app.desktop_update_stage == ''
}

fn update_settings_outline_count(element ui2.Element, border u32) int {
	mut count := 0
	if element.key == 'surface' {
		assert element.box.transparent
		assert element.box.border_color == border
		assert element.box.border_left == 1 && element.box.border_top == 1
		assert element.box.border_right == 1 && element.box.border_bottom == 1
		assert !element.children.any(it.key == 'fill')
		count++
	}
	for child in element.children { count += update_settings_outline_count(child, border) }
	return count
}

fn test_update_page_preserves_outline_without_layered_backgrounds() ! {
	previous_mode := workbench_appearance_mode
	previous_system := workbench_system_appearance
	defer {
		workbench_appearance_mode = previous_mode
		workbench_system_appearance = previous_system
		apply_workbench_appearance()
	}
	for mode in [ui2.ComponentThemeMode.light, .dark] {
		set_workbench_appearance_mode(mode)
		for state in 0 .. 4 {
			app := Workshop{
				desktop_update_busy: state == 0
				desktop_update_checked: state != 0
				desktop_update_result: if state == 2 {
					DesktopUpdateResult{error: 'Network unavailable'}
				} else if state == 3 {
					DesktopUpdateResult{update: host.DesktopUpdate{version: '9.9.9', url: 'https://github.com/guweigang/vhttpd/releases'}}
				} else { DesktopUpdateResult{} }
			}
			config := app.update_settings_config()
			assert config.transparent
			assert config.group_variant == .outline
			assert config.pages[0].groups[0].items.len == if state == 3 { 2 } else { 1 }
			root := ui2.settings(config)!
			ui2.validate_element_tree(root)!
			assert config.pages[0].groups[1].items[0].key == 'general.runtime_update'
			assert update_settings_outline_count(root, config.theme.border) == 2
		}
	}
}
