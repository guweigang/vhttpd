module main

import ui

__global menu_probe_form_open = false

fn probe_menus() {
	ui.set_menu_bar([ui.Menu{
		title: 'Project'
		items: [ui.MenuItem{id: 'new', title: 'New', enabled: !menu_probe_form_open, shortcut: 'cmd+n'}]
	}])
}

fn probe_screen() ui.Element {
	return ui.screen(0xffffff, [
		ui.label('state', if menu_probe_form_open { 'FORM OPEN' } else { 'HOME' },
			ui.rect(20, 20, 300, 35), ui.TextStyle{size: 18}),
		ui.text_field('fixture', 'fixture', '', ui.rect(20, 70, 400, 35),
			ui.BoxStyle{}, ui.TextStyle{size: 16}, 0),
	])
}

fn probe_command(id string) {
	if id != 'new' { return }
	menu_probe_form_open = true
	probe_menus()
	ui.refresh()
	ui.focus('fixture')
}

fn probe_key(key string) {
	if key == 'cmd+n' { probe_command('new') }
}

fn probe_physical_key(event ui.KeyEvent) {
	if event.code != .escape { return }
	// This is the workbench's existing cancel pattern: the typed callback is
	// also invoked from UI2Window.performKeyEquivalent, before native handling.
	menu_probe_form_open = false
	probe_menus()
	ui.consume_key()
	ui.refresh()
}

fn main() {
	probe_menus()
	ui.on_key(probe_key)
	ui.on_key_event(probe_physical_key)
	ui.run_window('ui Menu Escape Probe', 500, 260, probe_screen, probe_command)
}
