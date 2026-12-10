module main

import host
import math
import ui2

const sidebar_environments_id = 'sidebar_environments'

struct SidebarEnvironmentReveal {
mut:
	identity string
	index int = -1
	height f64
	remaining int
}

fn (mut reveal SidebarEnvironmentReveal) next_offset(config ui2.ListConfig, identity string, index int) ?f64 {
	if reveal.identity != identity || reveal.index != index || reveal.height != config.frame.height {
		reveal.identity = identity
		reveal.index = index
		reveal.height = config.frame.height
		// A first request can meet the previous native viewport, for example
		// when the selected project was just appended. Retry after layout.
		reveal.remaining = 3
	}
	if index < 0 || reveal.remaining == 0 { return none }
	offset := ui2.list_reveal_offset(config, config.items[index].id) or { return none }
	if math.abs(offset - config.offset) <= 1 {
		reveal.remaining = 0
		return none
	}
	reveal.remaining--
	return offset
}

fn sidebar_environment_state_color(state string) u32 {
	return if state.contains('失败') || state.contains('待') || state.contains('未就绪') {
		workbench_colors.warning
	} else if state in ['运行中', 'SSH 已连接'] {
		workbench_colors.green
	} else {
		workbench_colors.muted
	}
}

fn (app &Workshop) sidebar_environment_list(frame ui2.Rect) (ui2.ListConfig, string, int, map[string]u32) {
	mut items := []ui2.ListItem{}
	mut colors := map[string]u32{}
	mut identity := ''
	mut index := -1
	if app.environment_id == '' {
		for i, project in app.projects {
			status := app.config_statuses[project.config_path] or { host.ConfigStatus{} }
			state := match status.state {
				.pending { '配置待生效' }
				.unavailable { if status.pending { '待生效 · 检查失败' } else { '生效检查失败' } }
				else {
					if app.local_processes[project.config_path] == .running || (app.snapshot.project == project.config_path && app.snapshot.phase == .running) { '运行中' } else { '配置入口' }
				}
			}
			id := 'project_${i}'
			items << ui2.ListItem{
				id: id
				title: project.name
				description: ui_text(environment_runtime_badge(app.local_environment_version(), state))
				enabled: !app.new_project && !app.creating && !app.restart_after && app.snapshot.sequence >= app.sequence
			}
			colors[id] = sidebar_environment_state_color(state)
			if i == app.selected {
				index = i
				identity = project.config_path
			}
		}
	} else {
		for i, profile in app.environment_profiles() {
			remote := app.remote_snapshot
			state := if profile.id != remote.profile_id || !remote.connected {
				'未连接'
			} else if remote.restarting {
				'正在重启'
			} else if remote.instance.startup_failed() {
				'重启失败 · 待修复'
			} else if !remote.instance.ready {
				'业务未就绪'
			} else if remote.config_status.pending {
				'配置待生效'
			} else {
				'SSH 已连接'
			}
			id := 'remote_select_' + profile.id
			items << ui2.ListItem{
				id: id
				title: profile.name
				description: ui_text(environment_runtime_badge(app.remote_environment_version(profile), state))
				enabled: !app.remote_snapshot.busy && !app.server_busy
			}
			colors[id] = sidebar_environment_state_color(state)
			if profile.id == app.remote_id && !app.show_servers {
				index = i
				identity = app.environment_id + '/' + profile.id
			}
		}
	}
	empty := if app.environment_id == '' {
		'暂无运行环境'
	} else if app.remote_profiles_error != '' {
		'项目列表读取失败，请刷新重试'
	} else {
		'此位置暂无运行环境'
	}
	return ui2.ListConfig{
		id: sidebar_environments_id
		frame: frame
		items: items
		state: ui2.ListState{selected: if index >= 0 { [items[index].id] } else { []string{} }}
		bordered: false
		empty_title: ui_text(empty)
		accessibility_label: ui_text('运行环境')
		theme: ui2.ComponentTheme{
			...workbench_component_theme
			background: workbench_colors.sidebar
			foreground: workbench_colors.ink
			muted_foreground: workbench_colors.muted
			primary: workbench_colors.accent
		}
	}, identity, index, colors
}

fn workbench_list_rows(element ui2.Element, list_id string, colors map[string]u32, focused string) ui2.Element {
	if row := ui2.list_press(list_id, element.id) {
		id := if list_id == sidebar_environments_id { element.id } else { row.item_id }
		mut labels := []ui2.Element{cap: element.children.len + 1}
		for i, child in element.children {
			labels << ui2.Element{
				...child
				text_style: ui2.TextStyle{...child.text_style, lines: 1, color: if i == 1 {
					colors[row.item_id] or { child.text_style.color }
				} else { child.text_style.color }}
			}
		}
		// A native transparent hit target keeps AppKit keyboard focus and AX
		// activation available while the list component owns row visuals.
		labels << ui2.Element{
			...ui2.button(id, '', ui2.rect(0, 0, element.frame.width, element.frame.height),
				ui2.BoxStyle{transparent: true}, ui2.TextStyle{})
			action_id: row.item_id
			enabled: element.enabled
			tooltip: element.accessibility_label
			accessibility_label: element.accessibility_label
			accessibility_value: element.accessibility_value
		}
		box := if element.accessibility_value == 'selected' {
			ui2.BoxStyle{...element.box, bg: workbench_colors.soft_accent, transparent: false, radius: 6}
		} else { element.box }
		return ui2.Element{
			...element
			id: element.id + '_container'
			button_behavior: false
			accessibility_role: ''
			accessibility_label: ''
			box: if element.enabled && id == focused { workbench_focus_outline(box, 6) } else { box }
			children: labels
		}
	}
	return ui2.Element{...element, children: element.children.map(workbench_list_rows(it, list_id, colors, focused))}
}

fn workbench_managed_list(id string) bool {
	return id.starts_with('workbench_list_') || id in [sidebar_environments_id,
		workspace_apps_list_id, runtime_releases_list_id, history_versions_list_id, application_variables_list_id]
}

fn workbench_item_list_height(items []ui2.ListItem, maximum f64) f64 {
	return math.min(workbench_item_list_content_height(items), maximum)
}

fn workbench_item_list_content_height(items []ui2.ListItem) f64 {
	mut height := 12.0
	for item in items { height += ui2.list_row_height(item, .medium) }
	return height
}

fn workbench_item_list(id string, title string, frame ui2.Rect, items []ui2.ListItem, selected string) !ui2.Element {
	list := ui2.list(ui2.ListConfig{
		id: id
		frame: frame
		items: items
		state: ui2.ListState{selected: if selected != '' { [selected] } else { []string{} }}
		bordered: false
		accessibility_label: title
		theme: ui2.ComponentTheme{
			...workbench_component_theme
			background: workbench_colors.sidebar
			foreground: workbench_colors.ink
			muted_foreground: workbench_colors.muted
		}
	})!
	return workbench_list_rows(list, id, map[string]u32{}, workbench_focused_id())
}

fn (mut app Workshop) sidebar_environments_view(frame ui2.Rect) !ui2.Element {
	config, identity, index, colors := app.sidebar_environment_list(frame)
	scroll := ui2.list_scroll_id(config.id)
	scale := $if windows { windows_display_scale() } $else { 1.0 }
	positioned := ui2.ListConfig{...config, offset: ui2.scroll_offset(scroll) / scale}
	rows := ui2.list(positioned)!
	if offset := app.sidebar_environment_reveal.next_offset(positioned, identity, index) {
		ui2.scroll_to_offset(scroll, offset * scale)
	}
	return workbench_list_rows(rows, config.id, colors, workbench_focused_id())
}
