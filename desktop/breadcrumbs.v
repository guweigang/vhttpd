module main

import ui2

fn workbench_breadcrumb(id string, frame ui2.Rect, items []ui2.BreadcrumbItem) ui2.Element {
	trail := ui2.breadcrumb(ui2.BreadcrumbConfig{
		id: id
		frame: frame
		items: items
		theme: workbench_component_theme
	}) or { return ui2.view(id, frame, ui2.BoxStyle{transparent: true}, []) }
	return ui2.Element{...trail, accessibility_label: ui_text('页面路径')}
}

fn workbench_child_breadcrumb(id string, frame ui2.Rect, parent string, action string, current string) ui2.Element {
	return workbench_breadcrumb(id, frame, [
		ui2.BreadcrumbItem{id: 'parent', label: parent, action_id: action},
		ui2.BreadcrumbItem{id: 'current', label: current},
	])
}
