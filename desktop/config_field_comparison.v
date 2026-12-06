module main

import host
import ui2

struct ConfigFieldColumns {
	before string
	after string
}

fn config_field_columns(fields []host.ConfigFieldDiff) ConfigFieldColumns {
	mut before := []string{cap: fields.len}
	mut after := []string{cap: fields.len}
	for field in fields {
		name := if field.kind == 'Relay' && field.field.starts_with('options.') {
			field.field.all_after('options.')
		} else if field.kind == 'Relay' && field.field == 'ingress' {
			'listener'
		} else {
			field.field
		}
		heading := '${ui_text(field.kind)} ${field.component} · ${name} · ${ui_text(field.change)}' +
			if field.redacted { ui_text('（敏感值已脱敏）') } else { '' }
		// Use only the host's display values. These already omit sensitive
		// values and keep the change visible even if both sides are masked.
		before << config_field_column_entry(heading, field.before, field.source_before)
		after << config_field_column_entry(heading, field.after, field.source_after)
	}
	return ConfigFieldColumns{before: before.join('\n\n'), after: after.join('\n\n')}
}

fn config_field_column_entry(heading string, value string, source string) string {
	return heading + '\n' + value + if source != '' { '\n' + ui_text('来源：') + source } else { '' }
}

fn config_field_comparison(id string, fields []host.ConfigFieldDiff, before_title string, after_title string, y f64, width f64) ([]ui2.Element, f64) {
	if fields.len == 0 { return []ui2.Element{}, y }
	content := config_field_columns(fields)
	stacked := width < 620
	pane_width := if stacked { width } else { (width - 12) / 2 }
	pane_height := if fields.len == 1 { 136.0 } else { 230.0 }
	mut panes := []ui2.Element{}
	for i in 0 .. 2 {
		x := if stacked { 0.0 } else { f64(i) * (pane_width + 12) }
		top := if stacked { y + f64(i) * (pane_height + 12) } else { y }
		pane := config_field_pane(id + if i == 0 { '_before' } else { '_after' },
			if i == 0 { before_title } else { after_title },
			if i == 0 { content.before } else { content.after },
			ui2.rect(x, top, pane_width, pane_height)) or { continue }
		panes << pane
	}
	end := if stacked { y + pane_height * 2 + 12 } else { y + pane_height }
	return panes, end
}

fn config_field_pane(id string, title string, text string, frame ui2.Rect) !ui2.Element {
	metrics := ui2.component_metrics(.small)
	body := workspace_text(id + '_values', text, 0, frame.width - 2 * metrics.padding,
		frame.height - 2 * metrics.padding - metrics.height)
	return ui2.group_box(ui2.GroupBoxConfig{
		id: id
		frame: frame
		title: title
		children: [body]
		size: .small
		theme: workbench_component_theme
	})
}
