module main

import host
import os
import ui2

struct CreationResult {
	project    host.Project
	registered bool
	error      string
}

fn (mut app Workshop) show_new_project() {
	if app.new_project { return }
	if app.runtime_busy {
		app.show_runtime = true
		return
	}
	if app.snapshot.pid != 0 || app.snapshot.phase in [.starting, .stopping] { return }
	app.new_project = true
	app.new_name = 'my-vhttpd'
	app.new_template = 2
	app.new_error = ''
	if app.new_parent == '' { app.new_parent = os.home_dir() }
}

fn (mut app Workshop) submit_new_project() {
	if app.creating { return }
	options := host.CreateProjectOptions{
		name:       app.new_name
		parent_dir: app.new_parent
		template:   host.project_templates()[app.new_template].id
	}
	target := host.project_target(options) or {
		app.new_error = err.msg()
		return
	}
	if os.exists(target) || os.is_link(target) {
		app.new_error = '项目目录已经存在，请更换名称或存放目录。'
		return
	}
	app.new_error = ''
	app.creating = true
	spawn create_and_register(options, app.registry, app.projects.clone(), app.creation_results)
}

fn create_and_register(options host.CreateProjectOptions, registry string, projects []host.Project, results chan CreationResult) {
    existing := os.join_path(options.parent_dir, options.name, 'vhttpd.toml')
    project := if options.template == 'environment' && os.is_file(existing) {
        loaded := host.project_from_file(existing, '') or {results <- CreationResult{error: err.msg()}; return}
        host.inspect_project(loaded) or {results <- CreationResult{error: err.msg()}; return}
        loaded
    } else {
        host.create_project(options) or {
            results <- CreationResult{error: '创建失败：${err}'}
            return
        }
    }
	mut next := projects.clone()
	next << project
	host.save_projects(registry, next) or {
		results <- CreationResult{ project: project, error: '项目文件已创建，但登记保存失败：${err}。请保留项目并通过“导入项目”重新登记。目录：${project.workdir}' }
		return
	}
	results <- CreationResult{ project: project, registered: true }
}

fn (mut app Workshop) poll_creation() {
	select {
		result := <-app.creation_results {
			app.creating = false
			if !result.registered {
				app.new_project = true
				app.new_error = result.error
				return
			}
			app.projects << result.project
			app.selected = app.projects.len - 1
			app.snapshot = host.Snapshot{}
			app.show_history = false
			app.show_history_diff = false
			app.show_config_diff = false
			app.show_rollback = false
			app.show_details = false
			app.new_project = false
			app.new_error = ''
			app.notice = '项目已创建并登记。'
			if app.new_auto_start { app.launch() } else { app.select_current() }
		}
		else {
		}
	}
}

fn input(id string, value string, placeholder string, x f64, y f64, width f64, enabled bool) ui2.Element {
	el := ui2.text_field_with_change_and_submit(id, 'form_submit', placeholder, value, ui2.rect(x, y, width, 36),
		ui2.BoxStyle{ bg: workbench_colors.paper, radius: 6, border_color: if ui2.focused_id() == id { workbench_colors.accent } else { workbench_colors.line }, border_left: 1, border_right: 1, border_top: 1, border_bottom: 1 },
		ui2.TextStyle{ size: 13, color: workbench_colors.ink }, 0)
	return ui2.Element{ ...el, enabled: enabled, accessibility_label: match id {
		'new_name' { '项目名称' }
		'new_parent' { '项目存放目录' }
		'server_name', 'remote_name', 'shared_name' { '显示名称' }
		'server_host', 'remote_host' { 'SSH 主机' }
		'server_user', 'remote_user' { 'SSH 用户' }
		'server_port', 'remote_port' { 'SSH 端口' }
		'server_password', 'remote_password' { 'SSH 登录密码（仅本次会话）' }
		'remote_token' { 'Admin Token' }
		'server_admin_port', 'remote_admin_port' { 'Admin 端口' }
		else { placeholder }
	} }
}

fn new_template_choices(app &Workshop, frame ui2.Rect) !ui2.Element {
	templates := host.project_templates()
	options := templates.map(ui2.RadioOption{
		value: it.id
		label: ui_text(it.title)
		description: ui_text(it.description)
	})
	return workbench_radio_group(ui2.RadioGroupConfig{
		id: 'new_template_group'
		frame: frame
		options: options
		selected: if app.new_template >= 0 && app.new_template < templates.len { templates[app.new_template].id } else { '' }
		enabled: !app.creating
		accessibility_label: ui_text('选择初始化方式')
	}, []string{len: templates.len, init: 'new_template_${index}'})
}

fn new_project_view(app &Workshop, x f64, width f64) []ui2.Element {
	template_frame := ui2.rect(x + 4, 169, width - 8, 171)
	section_gap := 12.0
	mut details_y := template_frame.y + section_gap
	mut elements := [
		workbench_breadcrumb('new_breadcrumb', ui2.rect(x, 25, width, 32), [
			ui2.BreadcrumbItem{id: 'local', label: ui_text('本地运行环境'), action_id: 'new_cancel', enabled: !app.creating},
			ui2.BreadcrumbItem{id: 'current', label: ui_text('新建运行环境')},
		]),
		label('new_title', '新建运行环境', x, 73, width, 26, workbench_colors.ink),
		label('new_intro', '先创建基础运行环境，再从应用页独立安装应用。', x, 110, width, 13, workbench_colors.muted),
		label('template_label', '1  选择初始化方式', x, 146, width, 13, workbench_colors.ink),
	]
	if group := new_template_choices(app, template_frame) {
		last_option := group.children.last()
		height := last_option.frame.y + last_option.frame.height
		elements << ui2.Element{...group, frame: ui2.Rect{...group.frame, height: height}}
		details_y += height
	}
	elements << label('new_name_label', '2  填写项目名称', x, details_y, width, 13, workbench_colors.ink)
	name := input('new_name', app.new_name, 'my-vjsx-app', x, details_y + 27, width, !app.creating)
	elements << name
	elements << label('new_parent_label', '3  选择存放目录', x, name.frame.y + name.frame.height + section_gap, width, 13, workbench_colors.ink)
	elements << input('new_parent', app.new_parent, '选择已有文件夹', x, details_y + 102, width - 103, !app.creating)
	elements << button('new_choose_parent', '选择目录…', x + width - 92, details_y + 102, 92, false, !app.creating)
	target := os.join_path(app.new_parent, app.new_name.trim_space())
	elements << label('new_target', '将创建：${target}', x, details_y + 144, width, 11, workbench_colors.muted)
	check := ui2.checkbox('new_auto_start', '创建后立即启动，并打开浏览器 Admin UI', app.new_auto_start, ui2.rect(x, details_y + 174, width, 26), ui2.TextStyle{ size: 13, color: workbench_colors.ink })
	elements << ui2.Element{ ...check, enabled: !app.creating }
	message := if app.new_error != '' {
		app.new_error
	} else {
		if app.creating {
			'正在准备项目文件，请稍候。'
		} else {
			'项目保存在上方目录。创建时自动选择可用端口，已有目录不会覆盖。'
		}
	}
	if app.new_error != '' || app.creating {
		elements << state_notice('new_message', if app.new_error != '' { '创建未完成' } else { '正在创建项目' }, message, ui2.rect(x, details_y + 215, width, 104), if app.new_error != '' { 'danger' } else { 'info' })
	} else {
		elements << label('new_message', '自动选择可用端口；已有目录不会覆盖。', x, details_y + 215, width, 12, workbench_colors.muted)
		elements << label('new_keyboard_help', 'Tab 切换输入 · Return 创建 · Esc 返回', x, details_y + 232, width, 11, workbench_colors.muted)
	}
	footnote := elements.last().frame
	submit_y := footnote.y + footnote.height + 14
	elements << button('new_cancel', '取消', x, submit_y, 78, false, !app.creating)
	elements << button('new_submit', if app.creating {
		'正在创建…'
	} else if app.new_auto_start {
		'创建并启动'
	} else {
		'创建项目'
	}, x + width - 136, submit_y, 136, true, !app.creating)
	return elements
}
