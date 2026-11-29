module main

import host
import ui2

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
			assert update_settings_outline_count(root, config.theme.border) == 1
		}
	}
}
