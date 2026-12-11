module main

$if ui_custom_rendering ? {
	import gg
	import sokol.sapp

	fn set_workbench_window_title(title string) {
		if sapp.isvalid() { gg.set_window_title(title) }
	}
} $else {
	import ui

	fn set_workbench_window_title(title string) {
		ui.set_window_title(title)
	}
}
