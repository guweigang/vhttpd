module main

import ui
import os

#flag windows -ldwmapi
#include "@VMODROOT/desktop/workbench_window_windows.h"

fn C.vhttpd_workbench_activate_windows(voidptr)
fn C.vhttpd_workbench_hide_windows(voidptr)
fn C.vhttpd_workbench_configure_windows(voidptr, fn ())
fn C.vhttpd_workbench_schedule_windows_appearance(voidptr, int)
fn C.vhttpd_workbench_verify_private_fonts() int

// ui's Win32 backend has already created and shown the HWND at this point.
fn C.vhttpd_workbench_close_to_tray(voidptr, int)

fn set_workbench_close_to_tray(enabled bool) { C.vhttpd_workbench_close_to_tray(ui.native_window_handle(), int(enabled)) }

fn configure_workbench_window(handle voidptr) {
	if handle != unsafe { nil } {
		C.vhttpd_workbench_configure_windows(handle, windows_system_appearance_changed)
		update_workbench_windows_appearance()
		app := unsafe { workshop }
		configure_workbench_tray(app.brand_mark, @VMODROOT)
		set_workbench_close_to_tray(ui.tray_visible())
		if marker := os.getenv_opt('VHTTPD_DESKTOP_CI_READY') {
			if C.vhttpd_workbench_verify_private_fonts() == 0 {
				eprintln('Bundled Sarasa Term SC font probe failed')
				set_workbench_close_to_tray(false)
				ui.quit()
				return
			}
			os.write_file(marker, 'ready; Sarasa Term SC regular/bold; CJK glyphs verified') or {}
		}
	}
}

fn bring_workbench_forward() {
	C.vhttpd_workbench_activate_windows(ui.native_window_handle())
}

fn hide_workbench_window() { C.vhttpd_workbench_hide_windows(ui.native_window_handle()) }

fn update_workbench_windows_appearance() {
	dark := ui.component_theme_mode_is_dark(workbench_appearance_mode, workbench_system_appearance)
	C.vhttpd_workbench_schedule_windows_appearance(ui.native_window_handle(), int(dark))
}

fn windows_system_appearance_changed() {
	if workbench_appearance_mode == .system {
		workbench_appearance_checked_at = 0
		ui.request_refresh()
	}
}
