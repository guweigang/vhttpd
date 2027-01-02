module main

import os
import ui

fn configure_workbench_tray(brand_mark string, root string) {
	if !ui.tray_supported() { return }
	mut icon := if os.is_file(brand_mark) { brand_mark } else { 'symbol:server.rack' }
	$if macos {
		if os.is_file(brand_mark) { icon = 'template:' + brand_mark }
	}
	$if windows {
		icon = os.join_path(os.dir(brand_mark), 'vhttpd-tray.ico')
		if !os.is_file(icon) {
			icon = os.join_path(root, 'desktop', 'assets', 'vhttpd-tray.ico')
		}
	}
	set_workbench_tray(icon)
}

fn set_workbench_tray(icon string) {
	app := unsafe { workshop }
	ui.set_tray(ui.TrayConfig{
		icon: icon
		tooltip: 'vhttpd workbench'
		primary_action: 'tray:open'
		menu: workbench_tray_menu(!app.creating)
	})
}

fn workbench_tray_menu(available bool) []ui.MenuItem {
	return [
		ui.menu_item('tray:open', ui_text('打开工作台')),
		ui.MenuItem{...ui.menu_item('tray:updates', ui_text('检查更新…')), enabled: available},
		ui.menu_separator(),
		ui.menu_item('tray:quit', ui_text('退出工作台')),
	]
}

fn (app &Workshop) refresh_workbench_tray() {
	if !ui.tray_visible() { return }
	current := ui.tray()
	menu := workbench_tray_menu(!app.creating)
	if current.menu != menu { ui.set_tray(ui.TrayConfig{...current, menu: menu}) }
}
