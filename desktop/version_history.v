module main

import host
import ui2

const history_versions_list_id = 'history_versions_list'

fn (mut app Workshop) open_version_history() {
	app.show_history = true
	app.show_history_diff = false
	app.history_custom_base = false
	versions := app.snapshot.recovery_history
	if versions.len > 0 {
		app.history_after = versions[0].id
		app.history_before = versions[if versions.len > 1 { 1 } else { 0 }].id
	}
}

fn (mut app Workshop) compare_selected_versions() {
	if app.history_before == '' || app.history_after == '' { return }
	app.show_history_diff = true
	next := app.sequence + 1
	select {
		app.worker.commands <- host.Command{action: .compare_history, sequence: next, before_id: app.history_before, version_id: app.history_after} { app.sequence = next }
		else { app.notice = '操作正在处理，请稍候。' }
	}
}

fn (mut app Workshop) preview_selected_version(id string) {
	app.show_rollback = true
	app.rollback_version = id
	next := app.sequence + 1
	select {
		app.worker.commands <- host.Command{action: .preview_rollback, sequence: next, version_id: id} { app.sequence = next }
		else { app.notice = '操作正在处理，请稍候。' }
	}
}

fn version_history_view(app &Workshop, width f64) []ui2.Element {
	if app.show_history_diff { return history_comparison_view(app, width) }
	versions := app.snapshot.recovery_history
	mut rows := [
		workbench_child_breadcrumb('history_breadcrumb', ui2.rect(0, 25, width, 32), app.projects[app.selected].name, 'history_close', ui_text('版本历史')),
		label('history_title', ui_text('版本历史'), 0, 65, width, 24, workbench_colors.ink),
		back_button('history_close', ui_text('返回工作台'), 0, 108, 125, true),
		label('history_help', ui_text('查看变化只读 · 恢复前可预览'), 143, 116, width - 143, 11, workbench_colors.muted),
		label('history_retention', ui_text('只记录已确认生效的配置，自动保留最近最多 20 个版本。'), 0, 157, width, 11, workbench_colors.muted),
	]
	if versions.len == 0 {
		if empty := ui2.empty_state(ui2.EmptyStateConfig{
			id: 'history_empty'
			frame: ui2.rect(0, 190, width, 102)
			title: ui_text('尚无已生效版本')
			description: ui_text('首次启动并确认配置生效后，会自动记录版本。')
			theme: workbench_component_theme
		}) {
			rows << empty
		}
		return rows
	}
	selected := versions.filter(it.id == app.history_after)
	current := if selected.len > 0 { selected[0] } else { versions[0] }
	mut items := []ui2.ListItem{cap: versions.len}
	for v in versions {
		mut details := [
			ui_text('${v.file_count} 个配置来源'),
			ui_text(if v.saved { '已保存' } else { '尚未保存' }),
		]
		if v.latest { details << ui_text('最近生效') }
		if v.id == app.history_before { details << ui_text('对比基准 ✓') }
		items << ui2.ListItem{
			id: 'history_select_' + v.id
			title: ui_text('版本 ${v.number} · ') + v.confirmed_at
			description: details.join(' · ')
		}
	}
	list_height := if items.len > 5 { 280.0 } else { 12.0 + f64(items.len) * ui2.list_row_height(items[0], .medium) }
	if history := workbench_item_list(history_versions_list_id, ui_text('版本历史'),
		ui2.rect(0, 190, width, list_height), items, 'history_select_' + current.id) {
		rows << history
	}
	y := 190 + list_height + 12
	rows << button('history_before_' + current.id, if app.history_before == current.id { ui_text('对比基准 ✓') } else { ui_text('设为对比基准') }, 0, y, 128, false, true)
	rows << button('history_view_' + current.id, ui_text('查看变化'), 140, y, 112, true, true)
	rows << button('history_restore_' + current.id, if !history_can_restore(app, current.id) && current.latest { ui_text('当前已生效') } else { ui_text('恢复此版本') }, 264, y, 148, false, history_can_restore(app, current.id))
	return rows
}

fn history_comparison_view(app &Workshop, width f64) []ui2.Element {
	mut rows := [
		workbench_breadcrumb('compare_breadcrumb', ui2.rect(0, 25, width, 32), [
			ui2.BreadcrumbItem{id: 'environment', label: app.projects[app.selected].name, action_id: 'history_close'},
			ui2.BreadcrumbItem{id: 'history', label: ui_text('版本历史'), action_id: 'history_list'},
			ui2.BreadcrumbItem{id: 'current', label: ui_text('版本变化')},
		]),
		label('compare_title', ui_text('版本变化'), 0, 65, width, 24, workbench_colors.ink),
		back_button('history_list', ui_text('返回版本列表'), 0, 108, 125, true),
		button('history_restore_' + app.history_before, history_restore_title(app, app.history_before), 137, 108, 150, false, history_can_restore(app, app.history_before)),
	]
	if app.history_after != app.history_before {
		rows << button('history_restore_' + app.history_after, history_restore_title(app, app.history_after), 299, 108, 150, false, history_can_restore(app, app.history_after))
	}
	mut lines := []string{}
	comparison := app.snapshot.history_comparison
	ready := comparison.before_id == app.history_before && comparison.after_id == app.history_after && comparison.before_id != ''
	if ready {
		lines << [ui_text(comparison.message), ui_text('对比基准：') + ui_text(comparison.before_label), ui_text('查看版本：') + ui_text(comparison.after_label)]
		if comparison.files.len > 0 {
			lines << ['', ui_text('配置来源变化：')]
			for file in comparison.files { lines << ui_text(file.change) + ' · ' + file.path }
		}
		if comparison.files.len == 0 && comparison.fields.len == 0 { lines << ui_text('两个版本没有文件或字段差异。') }
	} else {
		lines << if app.snapshot.message != '' { ui_text(app.snapshot.message) } else { ui_text('正在读取版本变化…') }
	}
	height := f64(if lines.len > 8 { 152 } else { lines.len * 17 + 30 })
	rows << workspace_text('history_diff', lines.join('\n'), 159, width, height)
	if ready {
		panes, _ := config_field_comparison('history_config_fields', comparison.fields, ui_text('对比基准：'),
			ui_text('查看版本：'), 171 + height, width)
		rows << panes
	}
	return rows
}

fn history_can_restore(app &Workshop, id string) bool {
	if id == '' || app.snapshot.phase !in [.running, .stopped, .failed] { return false }
	for version in app.snapshot.recovery_history {
		if version.id == id {
			return !(version.latest && app.snapshot.phase == .running && app.snapshot.config_status.state == .effective)
		}
	}
	return false
}

fn history_restore_title(app &Workshop, id string) string {
	for version in app.snapshot.recovery_history {
		if version.id == id { return '恢复版本 ${version.number}…' }
	}
	return '恢复版本…'
}
