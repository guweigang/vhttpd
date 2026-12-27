module main

import ui

// Keep the native hit targets and feedback of Workbench buttons. The group
// owns the heading, accessible name and padding. Measure translated captions
// before placing the next section, including any wrapped rows.
fn scoped_action(id string, title string, primary bool, enabled bool) ui.Element {
	return button(id, ui_text(title), 0, 0, 76, primary, enabled)
}

fn action_group(id string, title string, width f64, y f64, actions []ui.Element) ui.Element {
	metrics := ui.component_metrics(.medium)
	body, bottom := workspace_action_row(actions, width - 2 * metrics.padding, 0, 0)
	frame := ui.rect(0, y, width, metrics.height + bottom + 2 * metrics.padding)
	return ui.group_box(
		id:       id
		title:    ui_text(title)
		frame:    frame
		children: body
		theme:    ui.ComponentTheme{
			...workbench_component_theme
			background: workbench_colors.sidebar
			foreground: workbench_colors.ink
			border:     workbench_colors.line
		}
	) or { ui.view(id, frame, ui.BoxStyle{ transparent: true }, body) }
}
