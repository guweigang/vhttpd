module main

import ui2

fn workbench_radio_group(config ui2.RadioGroupConfig, actions []string) !ui2.Element {
	group := ui2.radio_group(ui2.RadioGroupConfig{
		...config
		theme: ui2.ComponentTheme{
			...workbench_component_theme
			background: workbench_colors.paper
			foreground: workbench_colors.ink
			muted_foreground: workbench_colors.muted
			border: workbench_colors.muted
			primary: workbench_colors.accent
			primary_foreground: workbench_colors.paper
		}
	})!
	focused := workbench_focused_id()
	mut children := []ui2.Element{cap: group.children.len}
	for i, option in group.children {
		mut content := option.children.clone()
		content << ui2.Element{
			...ui2.button(option.id, '', ui2.rect(0, 0, option.frame.width, option.frame.height),
				ui2.BoxStyle{transparent: true}, ui2.TextStyle{})
			action_id: actions[i]
			enabled: option.enabled
			accessibility_role: 'radio'
			accessibility_label: option.accessibility_label
			accessibility_value: option.accessibility_value
		}
		children << ui2.Element{
			...option
			id: option.id + '_container'
			button_behavior: false
			accessibility_role: ''
			accessibility_label: ''
			box: if option.enabled && option.id == focused { workbench_focus_outline(option.box, 6) } else { option.box }
			children: content
		}
	}
	return ui2.Element{...group, children: children}
}

fn ssh_auth_choices(id string, frame ui2.Rect, auth string, enabled bool, key_action string, password_action string) !ui2.Element {
	compact := frame.width < 460
	return workbench_radio_group(ui2.RadioGroupConfig{
		id: id
		frame: frame
		options: [
			ui2.RadioOption{value: 'key', label: ui_text(if compact { 'SSH 密钥' } else { '密钥 / SSH 配置' })},
			ui2.RadioOption{value: 'password', label: ui_text('密码登录')},
		]
		selected: if auth == 'password' { 'password' } else { 'key' }
		size: if compact { .small } else { .medium }
		orientation: .horizontal
		enabled: enabled
		accessibility_label: ui_text('SSH 认证方式')
	}, [key_action, password_action])
}

// Keep the native selection/keyboard behavior, while matching our text fields.
// AppKit's rounded popup bezel imposes a compact intrinsic height, so draw the
// field ourselves and let its borderless popup fill the entire hit area.
fn form_select(id string, title string, choices []string, frame ui2.Rect, enabled bool) ui2.Element {
	box := ui2.BoxStyle{
		bg: workbench_colors.paper
		radius: 6
		border_color: if enabled && workbench_focused_id() == id { workbench_colors.accent } else { workbench_colors.line }
		border_left: 1
		border_right: 1
		border_top: 1
		border_bottom: 1
	}
	style := ui2.TextStyle{size: 13, color: if enabled { workbench_colors.ink } else { workbench_colors.muted }}
	$if macos {
		popup := ui2.Element{
			...ui2.dropdown(id, title, choices, ui2.rect(10, 0, frame.width - 20, frame.height), ui2.BoxStyle{transparent: true}, style)
			enabled: enabled
		}
		return ui2.view(id + '_field', frame, box, [popup])
	}
	return ui2.Element{...ui2.dropdown(id, title, choices, frame, box, style), enabled: enabled}
}
