module main

import ui

fn menu_text_has_selection() bool { return ui.workbench_text_has_selection() }
fn menu_text_edit(action string) { ui.workbench_text_edit(action) }
fn configure_platform_menus() {}
fn menu_window_action(_action string) {}
