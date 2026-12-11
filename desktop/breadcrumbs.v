module main

import ui

fn workbench_breadcrumb(id string, frame ui.Rect, items []ui.BreadcrumbItem) ui.Element {
	trail := ui.breadcrumb(ui.BreadcrumbConfig{
		id: id
		frame: frame
		items: items
		theme: workbench_component_theme
	}) or { return ui.view(id, frame, ui.BoxStyle{transparent: true}, []) }
	return ui.Element{...trail, accessibility_label: ui_text('页面路径')}
}

fn workbench_child_breadcrumb(id string, frame ui.Rect, parent string, action string, current string) ui.Element {
	return workbench_breadcrumb(id, frame, [
		ui.BreadcrumbItem{id: 'parent', label: parent, action_id: action},
		ui.BreadcrumbItem{id: 'current', label: current},
	])
}
