module main

import ui2

fn state_colors(tone string) (u32, u32) {
	return match tone {
		'warning' { workbench_colors.warning_background, workbench_colors.warning }
		'danger' { workbench_colors.danger_background, workbench_colors.danger }
		'good' { workbench_colors.good_background, workbench_colors.green }
		else { workbench_colors.soft_accent, workbench_colors.accent }
	}
}

fn mix_workbench_color(base u32, tint u32, percent u32) u32 {
	mut color := u32(0)
	for shift in [0, 8, 16] {
		from := (base >> shift) & 0xff
		to := (tint >> shift) & 0xff
		color |= ((from * (100 - percent) + to * percent + 50) / 100) << shift
	}
	return color
}

fn workbench_loading(id string, stage string, frame ui2.Rect, background u32) !ui2.Element {
	return ui2.loading_spinner(ui2.LoadingSpinnerConfig{
		id: id
		frame: frame
		kind: .dots
		size: .small
		color: workbench_colors.accent
		background: background
		accessibility_label: ui_text(stage)
		theme: workbench_component_theme
	})
}

fn state_notice(id string, title string, detail string, frame ui2.Rect, tone string, loading ...bool) ui2.Element {
	tinted_bg, tint := state_colors(tone)
	semantic := tone in ['warning', 'danger', 'good']
	bg := if semantic {
		mix_workbench_color(workbench_colors.paper, tinted_bg, 50)
	} else {
		mix_workbench_color(workbench_colors.paper, workbench_colors.line, 35)
	}
	border := if semantic { mix_workbench_color(bg, tint, 22) } else { workbench_colors.line }
	ink := if semantic { tint } else { workbench_colors.ink }
	alert := ui2.inline_alert(ui2.InlineAlertConfig{
		id: id
		frame: frame
		title: ui_text(title)
		description: ui_text(detail)
		size: .small
		theme: ui2.ComponentTheme{
			...workbench_component_theme
			background: bg
			primary: border
			foreground: ink
			muted_foreground: workbench_colors.muted
		}
	}) or { return label(id, title + ' · ' + detail, frame.x, frame.y, frame.width, 12, ink) }
	mut children := []ui2.Element{cap: alert.children.len}
	for i, child in alert.children {
		part := if i == 0 && title != '' { 'title' } else { 'detail' }
		children << ui2.Element{...child, id: id + '_' + part}
	}
	if loading.len > 0 && loading[0] {
		if spinner := workbench_loading(id + '_loading', if detail == '' { title } else { detail },
			ui2.rect(frame.width - 34, 12, 20, 20), bg) {
			if title != '' && children.len > 0 {
				header := children[0]
				children[0] = ui2.Element{...header, frame: ui2.rect(header.frame.x, header.frame.y,
					frame.width - header.frame.x - 44, header.frame.height)}
			}
			children << spinner
		}
	}
	return ui2.Element{...alert, children: children}
}
