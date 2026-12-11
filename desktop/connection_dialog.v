module main

import ui

fn connection_dialog_width(bounds ui.Rect) f64 {
	return if bounds.width < 636 { bounds.width - 36 } else { 600.0 }
}

fn connection_dialog(id string, cancel_id string, title string, bounds ui.Rect, form []ui.Element, close_title ...string) !ui.Element {
	width := connection_dialog_width(bounds)
	form_width := width - 48
	dark := ui.component_theme_mode_is_dark(workbench_appearance_mode, workbench_system_appearance)
	desired_height := elements_height(form) + 84
	height := if desired_height < bounds.height - 48 { desired_height } else { bounds.height - 48 }
	body := [
		label(id + '_title', title, 24, 22, form_width - 112, 20, workbench_colors.ink),
		button(cancel_id, if close_title.len > 0 { close_title[0] } else { '取消' }, width - 112, 16, 88, false, true),
		ui.scroll(id + '_form', ui.rect(24, 60, form_width, height - 72), workbench_colors.paper, form),
	]
	return ui.modal_view(ui.ModalViewConfig{
		id:             id
		frame:          bounds
		open:           true
		auto_dismiss:   false
		content_width:  width
		content_height: height
		overlay_box:    ui.BoxStyle{ bg: 0x000000, opacity: if dark { 0.62 } else { 0.44 } }
		content_box:    ui.BoxStyle{
			bg:            workbench_colors.paper
			radius:        12
			border_color:  workbench_colors.line
			border_left:   1
			border_top:    1
			border_right:  1
			border_bottom: 1
			shadow:        ui.box_shadow(0x000000, if dark { 0.58 } else { 0.26 }, 26, 9)
		}
		content:        ui.view(id + '_body', ui.rect(0, 0, width, height),
			ui.BoxStyle{ transparent: true }, body)
	})
}
