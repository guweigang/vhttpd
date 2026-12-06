module main

import host
import ui2

const relay_picker_list_id = 'relay_picker_connections'
const relay_picker_list_height = 246.0

fn relay_picker_scroll_scale() f64 {
	$if windows { return windows_display_scale() }
	return 1
}

fn (app &Workshop) relay_picker_list(frame ui2.Rect) ui2.SearchableListConfig {
	items := app.catalog_items().filter(it.is_native()).map(ui2.ListItem{
		id: it.id
		title: it.name
		description: it.relay_id + ' · ' + shared_relay_endpoint(it.url)
	})
	return ui2.SearchableListConfig{
		id: relay_picker_list_id
		frame: frame
		query: app.relay_picker_query
		state: app.relay_picker_selection
		items: items
		placeholder: ui_text('搜索名称、Relay ID 或主机')
		empty_title: ui_text('没有匹配的连接')
		empty_description: ui_text('试试其他名称、Relay ID 或主机。')
		accessibility_label: ui_text('已保存的 Relay 连接')
		offset: ui2.scroll_offset(ui2.searchable_list_scroll_id(relay_picker_list_id)) / relay_picker_scroll_scale()
		theme: workbench_component_theme
	}
}

fn relay_picker_results(config ui2.SearchableListConfig, y f64) !ui2.ListConfig {
	results := ui2.searchable_list_list_config(config)!
	mut items := []ui2.ListItem{}
	for section in results.sections { items << section.items }
	height := if items.len == 0 { 96.0 } else { workbench_item_list_height(items, relay_picker_list_height) }
	return ui2.ListConfig{
		...results
		frame: ui2.rect(config.frame.x, y, config.frame.width, height)
	}
}

fn relay_picker_search_field(config ui2.SearchableListConfig) !ui2.Element {
	// Reuse the searchable list's input group and event IDs, while the page
	// owns the placement of the search field and results as siblings.
	pad := ui2.component_metrics(config.size).padding
	composite := ui2.searchable_list(ui2.SearchableListConfig{
		...config
		frame: ui2.Rect{...config.frame, width: config.frame.width + 2 * pad}
		items: []ui2.ListItem{}
	})!
	for child in composite.children {
		if child.key == 'search' {
			return ui2.Element{...child, frame: ui2.Rect{...child.frame, x: config.frame.x, y: config.frame.y}}
		}
	}
	return error('ui2 searchable list has no search field')
}

fn (app &Workshop) relay_picker_event_config() ui2.SearchableListConfig {
	bounds := workbench_bounds()
	width := if bounds.width > 760 { bounds.width } else { 760.0 }
	return app.relay_picker_list(ui2.rect(0, 0, width - app.sidebar_width() - 58, relay_picker_list_height))
}

fn (mut app Workshop) apply_relay_picker_step(config ui2.SearchableListConfig, step ui2.SearchableListStep) {
	query_changed := app.relay_picker_query != step.query
	app.relay_picker_query = step.query
	app.relay_picker_selection = if query_changed { ui2.ListState{...step.state, selected: []string{}} } else { step.state }
	field := ui2.searchable_list_field_id(config.id)
	if step.sync_field {
		ui2.set_text(field, step.query)
		ui2.focus(field)
	}
	if query_changed || step.reveal {
		scroll := ui2.searchable_list_scroll_id(config.id)
		next := relay_picker_results(ui2.SearchableListConfig{
			...config
			query: step.query
			state: app.relay_picker_selection
		}, 0) or { return }
		offset := ui2.list_reveal_offset(next, step.state.active) or { 0.0 }
		ui2.scroll_to_offset(scroll, offset * relay_picker_scroll_scale())
	}
}

fn (mut app Workshop) handle_relay_picker_event(event string) bool {
	if !app.show_shared_relays || !app.shared_picker || !event.starts_with(relay_picker_list_id + ':') {
		return false
	}
	config := app.relay_picker_event_config()
	if step := ui2.searchable_list_update(config, event, ui2.text(ui2.searchable_list_field_id(config.id))) {
		app.apply_relay_picker_step(config, step)
	}
	return true
}

fn (mut app Workshop) handle_relay_picker_key(event ui2.KeyEvent) bool {
	if !app.show_shared_relays || !app.shared_picker || app.relay_attach_busy
		|| workbench_focused_id() != ui2.searchable_list_field_id(relay_picker_list_id) {
		return false
	}
	config := app.relay_picker_event_config()
	step := ui2.searchable_list_key(config, event) or { return false }
	if step.cancelled {
		app.handle_shared_relay_event('shared_close')
	} else {
		app.apply_relay_picker_step(config, step)
	}
	return true
}

fn (app &Workshop) relay_picker_target() string {
	if app.environment_id != '' {
		return app.environment_id + '/' + app.remote_id
	}
	if app.selected >= 0 && app.selected < app.projects.len {
		return app.projects[app.selected].config_path
	}
	return ''
}

fn (app &Workshop) relay_picker_ready() bool {
	if app.relay_attach_busy || app.relay_picker_target() == '' { return false }
	if app.environment_id != '' {
		return app.catalog_ready() && app.remote_snapshot.connected && !app.remote_snapshot.busy
			&& app.remote_snapshot.profile_id == app.remote_id && app.remote_snapshot.instance.ready
			&& app.remote_snapshot.instance.config_path != '' && app.remote_snapshot.sequence >= app.remote_sequence
	}
	return app.snapshot.project == app.relay_picker_target() && app.snapshot.sequence >= app.sequence
		&& app.snapshot.phase !in [.starting, .stopping]
}

fn (mut app Workshop) attach_saved_relay(id string) {
	if !app.show_shared_relays || !app.shared_picker || !app.relay_picker_ready() { return }
	items := app.catalog_items().filter(it.id == id && it.is_native())
	if items.len != 1 { return }
	relay := items[0]
	reply := chan host.SharedRelayAttachResult{cap: 1}
	if app.environment_id == '' {
		next := app.sequence + 1
		select {
			app.worker.commands <- host.Command{ action: .attach_shared_relay, sequence: next, project: app.projects[app.selected], shared_relay: relay, attach_reply: reply } {
				app.sequence = next
			}
			else {
				app.shared_message = '工作台正在处理操作，请稍后重试。'
				return
			}
		}
	} else {
		next := app.remote_sequence + 1
		profile := host.RemoteProfile{ id: app.remote_id, config_path: app.remote_snapshot.instance.config_path }
		select {
			app.remote_worker.commands <- host.RemoteCommand{ action: .attach_shared_relay, sequence: next, profile: profile, shared_relay: relay, attach_reply: reply } {
				app.remote_sequence = next
			}
			else {
				app.shared_message = '工作台正在处理操作，请稍后重试。'
				return
			}
		}
	}
	app.relay_attach_reply = reply
	app.relay_attach_busy = true
	app.relay_attach_target = app.relay_picker_target()
	app.relay_attach_name = relay.name
	app.relay_attach_id = relay.relay_id
	app.relay_attach_message = ''
	app.shared_message = ''
}

fn (mut app Workshop) poll_relay_attach() {
	if !app.relay_attach_busy { return }
	select {
		result := <-app.relay_attach_reply {
			app.relay_attach_busy = false
			if app.relay_attach_target != app.relay_picker_target() { return }
			if result.error != '' {
				app.shared_message = result.error
				return
			}
			app.relay_attach_message = if result.added {
				'已添加到运行环境'
			} else {
				'运行环境已使用此连接'
			}
			app.handle_shared_relay_event('shared_close')
		}
		else {
		}
	}
}

fn relay_picker_view(app &Workshop, width f64) []ui2.Element {
	mut rows := [
		label('relay_picker_title', '选择已保存的 Relay', 0, 26, width - 104, 20, workbench_colors.ink),
		back_button('shared_close', '返回', width - 92, 26, 92, !app.relay_attach_busy),
		ui2.label('relay_picker_target', ui_text('添加到运行环境 · ') + app.workspace_name(), ui2.rect(0, 72, width, 24), ui2.TextStyle{ size: 14, color: workbench_colors.ink }),
		ui2.label('relay_picker_hint', '添加后会在此运行环境启动时自动连接。如果环境已运行，重启后生效。', ui2.rect(0, 104, width, 46), ui2.TextStyle{ size: 12, color: workbench_colors.muted, lines: 3 }),
	]
	mut y := 162.0
	message := if app.relay_attach_busy {
		'正在校验并添加 Relay…'
	} else if app.shared_message != '' {
		app.shared_message
	} else if !app.catalog_ready() {
		'请先连接服务器以读取已保存的连接。'
	} else if !app.relay_picker_ready() {
		'请等待运行环境就绪。'
	} else {
		''
	}
	if message != '' {
		rows << ui2.label('relay_picker_status', message, ui2.rect(0, y, width, 48), ui2.TextStyle{ size: 12, color: workbench_colors.muted, lines: 3 })
		y += 56
	}
	config := app.relay_picker_list(ui2.rect(0, y, width, relay_picker_list_height))
	if config.items.len > 0 && !app.relay_attach_busy {
		if search := relay_picker_search_field(config) {
			if results_config := relay_picker_results(config, search.frame.y + search.frame.height + 8) {
				if results := ui2.list(results_config) {
					rows << [search, results]
					y = results.frame.y + results.frame.height + 12
					selected := config.items.filter(it.id in config.state.selected)
					id := if selected.len == 1 { selected[0].id } else { '' }
					rows << button('shared_attach_' + id, '添加到环境', width - 144, y + 8, 144, true,
						id != '' && app.relay_picker_ready())
				}
			}
		}
	} else if config.items.len == 0 && message == '' {
		if empty := ui2.empty_state(ui2.EmptyStateConfig{
			id: 'relay_picker_empty'
			frame: ui2.rect(0, y, width, 72)
			title: ui_text('这里还没有可添加的原生 Relay。')
			theme: workbench_component_theme
		}) {
			rows << empty
			y += 72
		}
	}
	rows << button('shared_relays', '管理已保存连接…', 0, y + 8, 174, false, !app.relay_attach_busy)
	return rows
}
