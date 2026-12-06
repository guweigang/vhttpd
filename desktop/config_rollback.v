module main

import host
import ui2

fn (mut app Workshop) confirm_config_restore() {
	preview := app.snapshot.rollback_preview
	if !preview.available || preview.id == '' || app.snapshot.phase !in [.running, .stopped, .failed] { return }
	next := app.sequence + 1
	select {
		app.worker.commands <- host.Command{action: .restore_rollback, sequence: next, rollback_id: preview.id} { app.sequence = next }
		else { app.notice = '操作正在处理，请稍候。' }
	}
}

fn config_rollback_view(app &Workshop, width f64) []ui2.Element {
	preview := app.snapshot.rollback_preview
	need_restart := preview.id == '' && app.snapshot.phase == .running && app.snapshot.config_status.pending
	need_start := preview.id == '' && app.snapshot.phase in [.stopped, .failed] && app.snapshot.message.contains('配置文件已恢复')
	mut rows := [
		workbench_child_breadcrumb('rollback_breadcrumb', ui2.rect(0, 25, width, 32),
			ui_text(if app.show_history { '版本历史' } else { '配置差异' }), 'rollback_close', ui_text('配置恢复')),
		label('rollback_title', ui_text('恢复到所选已生效版本'), 0, 65, width, 24, workbench_colors.ink),
		back_button('rollback_close', if app.show_history { ui_text('返回版本历史') } else { ui_text('返回差异详情') }, 0, 108, 125, true),
		button('preview_rollback', ui_text('重新预览'), 137, 108, 100, false, app.snapshot.phase in [.running, .stopped, .failed]),
		button(if need_restart { 'restart' } else if need_start { 'start' } else { 'restore_rollback' }, if need_restart { ui_text('重启并检查') } else if need_start { ui_text('启动并检查') } else { ui_text('恢复这份预览') }, 249, 108, 142, true, need_restart || need_start || (preview.available && app.snapshot.phase in [.running, .stopped, .failed])),
	]
	mut lines := []string{}
	if preview.id == '' {
		if app.snapshot.phase == .running && app.snapshot.config_status.state == .effective { lines << ui_text('整项目检查确认：配置已生效。') }
		lines << if app.snapshot.message != '' { ui_text(app.snapshot.message) } else { ui_text('正在生成整项目回滚预览…') }
	} else {
		lines << [ui_text('目标版本：') + ui_text(preview.version_label) + ui_text('\n确认时间：') + preview.baseline_at, ui_text(preview.message), ui_text('范围：所选版本的主配置与全部 include。'), '', ui_text('恢复文件与 include 关系：')]
		for file in preview.files { lines << ui_text(file.action) + ' · ' + file.path }
		lines << [ui_text('恢复前会再次检查文件，预览后发生外部修改将拒绝覆盖。'), if app.snapshot.phase == .running { ui_text('恢复后自动按整个项目检查生效；若仍有运行差异，可回工作台重启。') } else { ui_text('恢复后校验整个项目；当前项目未运行，启动后自动检查生效。') }]
	}
	height := f64(if lines.len > 9 { 170 } else { lines.len * 17 + 34 })
	rows << workspace_text('rollback_details', lines.join('\n'), 159, width, height)
	if preview.id != '' {
		panes, _ := config_field_comparison('rollback_config_fields', preview.fields, ui_text('当前：'),
			ui_text('恢复为：'), 171 + height, width)
		rows << panes
	}
	return rows
}
