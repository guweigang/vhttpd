module main

import app_bundle
import host
import app_meta
import app_variables
import os
import ui

fn (app &Workshop) component_target_missing() bool {
	return !app.component_remote() && !os.is_file(app.component_target)
}

fn (mut app Workshop) component_command(commit bool, build_frontend bool) {
	if app.component_target_missing() {
		app.component_error = host.component_target_missing
		return
	}
	mut values := map[string]string{}
	if commit {
		preview := app.active_component_preview()
		app_variables.validate_deployment_input(preview.missing_variables, app.component_variable_values) or {
			app.component_error = host.component_variable_hint(err.msg())
			return
		}
		values = app.component_variable_values.clone()
	}
	source := if app.gateway_editor.revision != '' && !app.component_deploy {
		app.gateway_change_project()
	} else if app.component_deploy {
		app.component_deploy_source
	} else {
		host.application_source_from_file(app.component_file) or {
			app.component_error = err.msg()
			return
		}
	}
	if app.component_remote() {
		if app.component_deploy && !app.component_deploy_targets().any(it.id == app.component_target) { return }
		if !app.server_snapshot.connected {
			app.component_error = '请先在连接与服务器页连接当前服务器。'
			return
		}
		next := app.server_sequence + 1
		select {
			app.server_worker.commands <- host.ServerCommand{
				build_frontend: build_frontend
				sequence:      next
				action:        if commit {
					.deploy
				} else {
					.prepare_deploy
				}
				project_id:    app.component_target
				server: app.server_snapshot.server
				resolve_target_installation: app.component_deploy
				deployment_source_app_id: app.component_deploy_app_id
				local_project: source
				adopt_engines:app.component_adopt_engines,
                target_installation_id: app.component_installation_id,
                component_id:  app.component_name
				deployment_variables: values
				deployment_id: app.server_snapshot.deployment_preview.id
			} {
				app.server_sequence = next
				app.server_busy = true
				app.component_sequence = next
				app.component_action = if commit { 'install' } else { 'preview' }
				app.component_selection_applied = false
				if commit {
					app.component_operation_id = app.server_snapshot.deployment_preview.id
					app.component_variable_values.clear()
				}
			}
			else {
				app.component_error = '操作队列繁忙，请稍候。'
			}
		}
	} else {
		if app.snapshot.project != app.component_target {
			app.component_error = '运行环境选择已变化，请重新打开安装页。'
			return
		}
		next := app.sequence + 1
		select {
			app.worker.commands <- host.Command{
				build_frontend: build_frontend
				sequence:         next
				action:           if commit {
					.install_component
				} else {
					.preview_component
				}
				component_source: source
				adopt_engines:app.component_adopt_engines,
                target_installation_id:app.component_installation_id,
                component_id:     app.component_name
				version_id:       app.snapshot.component_preview.id
				deployment_variables: values
				binary:           app.binary
			} {
				app.sequence = next
				app.component_sequence = next
				app.component_action = if commit { 'install' } else { 'preview' }
				app.component_selection_applied = false
				if commit {
					app.component_operation_id = app.snapshot.component_preview.id
					app.component_variable_values.clear()
				}
			}
			else {
				app.component_error = '操作队列繁忙，请稍候。'
			}
		}
	}
}

fn (mut app Workshop) handle_component_event(event string) bool {
	if app.show_component_install && app.variable_editor.profiles.deployment != '' && event.starts_with('profile_') {
		return app.handle_profile_event(event)
	}
	if event in ['component_open', 'application_new_open'] {
		app.variable_editor = ApplicationVariableEditor{}
		app.component_deploy = false
		app.component_deploy_connection_open = false
		app.component_deploy_server = ''
		app.component_variable_values.clear()
        app.component_adopt_engines=[]string{}
        app.component_installation_id = ''
        app.component_new = event == 'application_new_open'
        app.component_gateway = host.Gateway{routes:[app_bundle.GatewayRoute{path: '/', target: host.gateway_welcome_target}]}
        app.gateway_editor = app_bundle.GatewayView{}
        app.gateway_draft = GatewayDraft{}
        app.gateway_app_id = ''
        app.gateway_redirect = '0'
        app.component_template = 'vjsx-http'
        app.component_port = '0'
		app.show_component_install = true
		app.component_target = if app.environment_id == '' && app.selected >= 0 && app.selected < app.projects.len {
			app.projects[app.selected].config_path
		} else {
			app.remote_id
		}
		app.component_error = ''
		app.component_file = ''
		app.component_name = ''
		app.component_sequence = 0
		app.component_selection_applied = false
		app.component_action = ''
		app.component_operation_id = ''
		app.component_preview_before = if !app.component_remote() {
			app.snapshot.component_preview.id
		} else {
			app.server_snapshot.deployment_preview.id
		}
		app.component_prepared_name = ''
		app.component_prepared_file = ''
		return true
	}
	if !event.starts_with('component_') { return false }
	busy := app.server_busy || app.server_snapshot.busy || app.snapshot.sequence < app.sequence || app.deployment_running()
	if busy { return true }
	if app.handle_component_deployment_target(event) { return true }
	if event.starts_with('component_gateway_') {
        app.gateway_event(event)
        return true
    }
    if event.starts_with('component_resource_dns_') {
		app.component_gateway.resources[event.all_after('component_resource_')]=ui.text(event)
		app.reset_component_preview()
		return true
	}
	if event.starts_with('component_new_profile_') && app.component_preview_ready() {
		preview := app.active_component_preview()
		alias := event.all_after('component_new_profile_')
		if 'credentials.' + alias !in preview.missing_variables { return true }
		app.variable_editor = ApplicationVariableEditor{
			profiles: ProfileEditor{
				active:      true
				environment: true
				editing:     true
				deployment:  preview.id
				server:      app.server_snapshot.server_id
				target:      app.component_target
				catalog:     preview.credential_catalog
				alias:       alias
				kind:        preview.credential_catalog.requirements[alias].kind
			}
		}
		return true
	}
	if event.starts_with('component_variable_') {
		name := event.all_after('component_variable_')
		if app.component_preview_ready() && name in app.active_component_preview().missing_variables {
			app.component_variable_values[name] = ui.text(event)
		}
		return true
	}
	match event {
		'component_template_http', 'component_template_api', 'component_template_pipeline',
		'component_template_wechat', 'component_template_codexbot', 'component_template_gateway' {
			if event == 'component_template_gateway' && app.component_template != 'gateway' {
				app.component_port='443'
			} else if app.component_template=='gateway' && event!='component_template_gateway' {
				app.component_port='0'
			}
			app.component_template = match event {
				'component_template_gateway' { 'gateway' }
				'component_template_http' { 'vjsx-http' }
				'component_template_api' { 'vjsx-api' }
				'component_template_pipeline' { 'pipeline' }
				'component_template_wechat' { 'wechat-cloud-functions' }
				else { 'codexbot' }
			}
			app.reset_component_preview()
		}
        'component_dns_zone' {
            zone := ui.text(event)
            if app.component_gateway.routes.len == 1 && (app.component_gateway.routes[0].domain == '' || app.component_gateway.routes[0].domain == app.component_gateway.zone) {
                app.component_gateway.routes[0].domain = zone
            }
            app.component_gateway.zone = zone
            app.reset_component_preview()
        }
        'component_dns_provider' {
            app.component_gateway.provider=ui.text(event)
            app.component_gateway.resources.clear()
            app.reset_component_preview()
        }
        'component_dns_resolver' {
            app.component_gateway.resolver_url = dns_resolver_choices()[ui.text(event)] or { '' }
            app.reset_component_preview()
        }
        'component_dns_propagation' {
            app.component_gateway.propagation_timeout_seconds = ui.text(event)
            app.reset_component_preview()
        }
        'component_port' {app.component_port=ui.text(event);app.reset_component_preview()}
        'component_close' {
			app.show_component_install = false
			if app.component_deploy { app.remote_password = '' }
			app.component_deploy = false
			app.component_variable_values.clear()
		}
		'component_file' {
			if app.component_deploy { return true }
			app.component_file = ui.text(event)
			app.reset_component_preview()
		}
		'component_name' {
			app.component_name = ui.text(event)
			app.reset_component_preview()
		}
		'component_choose' {
			if app.component_deploy { return true }
			files := ui.open_file_dialog(
				title: ui_text('选择应用的 app.json 或组件配置（不能包含环境主配置）')
			)
			if files.len > 0 {
				source := host.application_source_from_file(files[0]) or {app.component_error=host.application_identity_hint(err.msg());return true}
                app.component_file=source.config_path
                meta := app_meta.read(source.workdir) or {app_meta.Manifest{}}
                app.component_name = if meta.id != '' {meta.name} else {os.file_name(source.workdir)}
				app.reset_component_preview()
			}
		}
		'component_prepare', 'component_build_prepare' {
			if app.component_deploy && !app.component_deploy_targets().any(it.id == app.component_target) { return true }
			app.component_variable_values.clear()
            if app.component_target_missing() {
                app.component_error = host.component_target_missing
                return true
            }
            if !app.component_deploy && (app.gateway_editor.revision != '' || (app.component_new && app.component_template=='gateway')) {
                available:=app.gateway_choices().values()
                if app.component_gateway.routes.any(!it.external && it.target != host.gateway_welcome_target && it.target !in available) {app.component_error='请为每条路由选择可用的目标应用。';return true}
            }
            if app.gateway_editor.read_only { return true }
            if app.gateway_editor.revision != '' && app.gateway_diff().len == 0 {
                app.component_error='路由没有变化。'
                return true
            }
            if app.component_new {
                if app.component_template=='gateway' {
                    if app.gateway_redirect.len>5 || app.gateway_redirect=='' || !app.gateway_redirect.bytes().all(it.is_digit()) {
                        app.component_error='请填写有效的 HTTP 跳转端口。'
                        return true
                    }
                    app.component_gateway.redirect_port=app.gateway_redirect.int()
                }
                if app.component_port.len>5 || app.component_port == '' || !app.component_port.bytes().all(it.is_digit()) {app.component_error='请填写有效的应用端口。';return true}
                mut gateway_cfg := app.component_gateway
                if app.component_template == 'gateway' {
                    rec_resolver, rec_timeout := host.recommended_dns_resolver_and_timeout(gateway_cfg.provider)
                    if gateway_cfg.resolver_url.trim_space() == '' && rec_resolver != '' {
                        gateway_cfg.resolver_url = rec_resolver
                    }
                    if gateway_cfg.propagation_timeout_seconds.trim_space() == '' && rec_timeout != '' {
                        gateway_cfg.propagation_timeout_seconds = rec_timeout
                    }
                }
                source := host.create_application_source(app.component_name,app.component_template,app.component_port.int(),gateway_cfg) or {
                    app.component_error=if app.component_template=='gateway' {err.msg()} else {host.application_identity_hint(err.msg())}
                    return true
                }
                app.component_file=source.config_path
            }
			app.component_error = ''
            if app.component_installation_id == '' && !app.component_deploy {
                source := host.application_source_from_file(app.component_file) or {app.component_error=host.application_identity_hint(err.msg());return true}
                app_meta.initialize(source.workdir,app.component_name,os.file_name(source.config_path)) or {app.component_error=host.application_identity_hint(err.msg());return true}
            }
			app.component_preview_before = if !app.component_remote() {
				app.snapshot.component_preview.id
			} else {
				app.server_snapshot.deployment_preview.id
			}
			app.component_prepared_name = app.component_name
			app.component_prepared_file = app.component_file
			app.component_command(false, event == 'component_build_prepare')
		}
		'component_commit' {
			if !app.component_preview_ready() || !app.component_variables_ready() { return true }
			if (app.component_prepared_file == '' && app.gateway_editor.revision == '') || app.component_prepared_name == '' {
				return true
			}
			preview := if !app.component_remote() {
				app.snapshot.component_preview
			} else {
				app.server_snapshot.deployment_preview
			}
			if preview.id == '' || preview.id == app.component_preview_before { return true }
			if app.component_prepared_name != app.component_name || app.component_prepared_file != app.component_file {
				return true
			}
			if app.component_deploy {
				targets := app.component_deploy_targets().filter(it.id == app.component_target)
				if targets.len == 1 && preview.config_path == targets[0].config_path
					&& ui_confirm_action('部署应用', ui_text('部署目标：') + app.remote_name + ' / ' + targets[0].name + '\n'
						+ ui_text('目标运行环境会短暂重启，失败时自动恢复。'), '部署', false) {
					app.component_command(true, false)
				}
				return true
			}
			if app.gateway_editor.revision != '' {
				if preview.installation.id == app.component_installation_id && preview.config_path == app.workspace_config_path()
					&& ui_confirm_action('发布网关路由',app.workspace_name()+' / '+app.component_name+'\n'+ui_text('目标运行环境会短暂重启，失败时自动恢复。'),'发布路由',true) {
					app.component_command(true,false)
				}
				return true
			}
			if ui_confirm_action(if app.component_adopt_engines.len > 0 {'迁移旧安装身份'} else if app.component_installation_id != '' {'更新应用'} else {'独立安装应用'}, if app.component_adopt_engines.len > 0 {'将所选旧应用整理为独立组件并增加身份记录；保留私有配置、数据库、存储和其他应用，原代码不删除。运行环境将短暂重启，失败时恢复。是否继续？'} else if app.component_installation_id != '' {'只更新已绑定应用的代码及配置，保留目标环境、共享资源和其他应用。运行中的环境将短暂重启，失败时恢复。是否继续？'} else {'只增加此应用的代码及主配置 include，保留其他应用和共享资源。若运行环境正在运行，将短暂停止并重启其中所有应用；启动失败会恢复。是否继续？'}, if app.component_adopt_engines.len > 0 {'迁移'} else if app.component_installation_id != '' {'更新'} else {'安装'}, false) {
				app.component_command(true, false)
			}
		}
		else {}
	}
	return true
}

fn component_installation_view(app &Workshop, width f64) []ui.Element {
	remote := app.component_remote()
	preview := if remote {
		app.server_snapshot.deployment_preview
	} else {
		app.snapshot.component_preview
	}
	busy := app.server_busy || app.server_snapshot.busy || app.snapshot.sequence < app.sequence || app.deployment_running()
	mut rows := [
		label('component_title', if app.component_deploy {'部署应用'} else if app.gateway_editor.revision!='' {'编辑网关路由'} else if app.component_adopt_engines.len > 0 {'迁移旧安装身份'} else if app.component_installation_id != '' {'更新应用'} else if app.component_new {'新建应用'} else {'安装独立应用'}, 0, 30, width - 130, 24, workbench_colors.ink),
		back_button('component_close', '返回应用', width - 110, 29, 110, !busy),
	]
	mut deploy_name_top := 0.0
	editing_routes := !app.component_deploy && app.gateway_editor.revision != ''
	if editing_routes {
		rows << label('component_gateway_instance',app.component_name+' · '+app.gateway_editor.zone+' · HTTPS :'+app.gateway_editor.port.str(),0,82,width,14,workbench_colors.ink)
	} else if app.component_deploy {
		rows << label('component_deploy_source', ui_text('本机应用：') + app.component_file, 0, 80, width, 12, workbench_colors.muted)
		target_rows, end_y := component_deployment_target_view(app, width, 120, busy)
		rows << target_rows
		if !app.component_deploy_targets().any(it.id == app.component_target) { return rows }
		deploy_name_top = end_y
	} else {
		mut target_name := os.file_name(os.dir(app.component_target))
		if remote {
			target_name = ui_text('所选运行环境')
			for p in app.server_snapshot.projects {
				if p.id == app.component_target {
					target_name = p.name
					break
				}
			}
			for p in app.remote_profiles {
				if p.id == app.component_target {
					target_name = p.name
					break
				}
			}
		}
		rows << label('component_target_label', ui_text('目标运行环境：') + app.display_environment_name() + ' / ' + target_name, 0, 80, width, 12, workbench_colors.muted)
		rows << state_notice('component_scope', if app.component_installation_id != '' {'核对绑定 → 预览变更 → 更新应用'} else if app.component_new {'选择模板 → 预览改动 → 创建应用'} else {'选择应用 → 预览改动 → 确认安装'}, if app.component_installation_id != '' {'按应用 UUID 和安装 UUID 更新已绑定副本。保留远端监听地址、环境资源、私有配置和未纳入部署的数据；已部署文件发生外部修改时将拒绝覆盖。'} else if app.component_new {'自动生成应用源码和组件配置，并安装到当前运行环境；无需另建进程或管理入口。'} else {'选择包含 component.toml 的应用工程。预览时会为旧工程创建 app.json；安装只新增代码和 include，资源沿用目标运行环境。'}, ui.rect(0, 110, width, 115), 'info')
		if app.component_new {
	        if templates := workbench_radio_group(ui.RadioGroupConfig{
	            id: 'component_template_choices'
	            frame: ui.rect(4, 250, width - 8, 76)
	            options: [
	                ui.RadioOption{value: 'vjsx-http', label: ui_text('HTTP 入门')},
	                ui.RadioOption{value: 'vjsx-api', label: 'JSON API'},
	                ui.RadioOption{value: 'pipeline', label: 'TOML Pipeline'},
	                ui.RadioOption{value: 'wechat-cloud-functions', label: ui_text('微信云函数')},
	                ui.RadioOption{value: 'codexbot', label: 'Codex Bot'},
                    ui.RadioOption{value: 'gateway', label: ui_text('HTTPS 网关')},
	            ]
	            selected: app.component_template
	            orientation: .horizontal
	            enabled: !busy
	            accessibility_label: ui_text('选择应用模板')
	        }, ['component_template_http', 'component_template_api', 'component_template_pipeline',
	            'component_template_wechat', 'component_template_codexbot', 'component_template_gateway']) {
	            rows << templates
	        }
	        port_top := 336.0
	        rows << label('component_port_label', if app.component_template=='gateway' {'HTTPS 端口（0 自动选择）'} else {'应用端口（0 自动选择）'}, 0, port_top + 7, width - 120, 12, workbench_colors.muted)
	        rows << input('component_port', app.component_port, '0', width - 100, port_top, 100, !busy)
	    } else {
		rows << label('component_file_label', '应用工程中的 app.json 或组件配置', 0, 250, width, 13, workbench_colors.ink)
		rows << input('component_file', app.component_file, '/path/to/application/component.toml', 0, 278, width - 110, !busy && app.component_installation_id == '')
		rows << button('component_choose', '选择文件…', width - 100, 278, 100, false, !busy && app.component_installation_id == '')

	    }
	}
	mut name_top := if editing_routes {122.0} else if app.component_deploy { deploy_name_top } else if app.component_new { 383.0 } else { 332.0 }
	if app.component_new && app.component_template=='gateway' {
		name_top=acme_instance_fields(app.component_gateway,width,name_top,!busy,mut rows)
        name_top=gateway_options(app,width,name_top,!busy,mut rows)
	}
    if !app.component_deploy && ((app.component_new && app.component_template=='gateway') || app.gateway_editor.revision!='') {
        name_top=gateway_routes_view(app,width,name_top,!busy && !app.gateway_editor.read_only,mut rows)
        if editing_routes && app.gateway_editor.read_only { return rows }
    }
	if !editing_routes {
	rows << label('component_name_label', '安装目录名（1–64 位字母、数字、短横线、下划线）', 0, name_top, width, 13, workbench_colors.ink)
	rows << input('component_name', app.component_name, 'my-app', 0, name_top + 28, width, !busy && app.component_installation_id == '')
	} else { name_top -= 74 }
	has_build := app.component_has_frontend_build()
	can_preview := !busy && !app.component_target_missing()
		&& (editing_routes || app.component_new || app.component_file != '') && app.component_name != ''
	if has_build {
		rows << button('component_build_prepare', if busy { '正在处理…' } else { '构建前端并预览' },
			0, name_top + 82, 180, true, can_preview)
		rows << button('component_prepare', '直接预览', 192, name_top + 82, 112, false, can_preview)
	} else {
		rows << button('component_prepare', if busy {
			'正在处理…'
		} else {
			if app.component_deploy {'预览部署'} else if app.gateway_editor.revision!='' {'预览路由变更'} else if app.component_installation_id != '' {'预览更新'} else {'预览并检查安装'}
		}, 0, name_top + 82, 180, true, can_preview)
	}
	mut y := name_top + 140
	title, message, tone := app.component_feedback()
	if message != '' {
		rows << state_notice('component_message', title, message, ui.rect(0, y, width, 104), tone)
		y += 122
	}
	if app.component_preview_ready() {
		changed := preview.files.filter(it.action != 'unchanged')
		rows << label('component_preview_heading', if app.component_deploy { '部署预览 · ${changed.len} 个文件变更' } else if app.component_installation_id != '' {'更新预览 · ${changed.len} 个文件变更'} else {'安装预览 · ${changed.len} 个文件变更'}, 0, y, width, 16, workbench_colors.ink)
		y += 36
		if editing_routes {
			for i, line in app.gateway_diff() {
				rows << label('gateway_diff_${i}',line,0,y,width,13,workbench_colors.ink)
				y += 30
			}
		}
		if preview.missing_variables.len > 0 {
			rows << label('component_required_variables', '填写目标环境的必填变量', 0, y, width, 14, workbench_colors.ink)
			y += 34
			for name in preview.missing_variables {
				if name.starts_with('credentials.') {
					alias := name.all_after('credentials.')
					requirement := preview.credential_catalog.requirements[alias]
					mut choices := preview.credential_catalog.profiles.filter(it.kind == requirement.kind).map(it.id)
					selected_profile := app.component_variable_values[name]
					if selected_profile != '' && selected_profile !in choices {
						choices << selected_profile
					}
					rows << label('component_credential_label_' + alias, alias + ' · ' + requirement.kind + '  ' + requirement.description, 0, y, width, 12, workbench_colors.muted)
					rows << form_select('component_variable_' + name, if choices.len == 0 {
						'请新建凭据组'
					} else if selected_profile == '' {
						'选择凭据组'
					} else {
						selected_profile
					}, choices, ui.rect(0, y + 24, width - 102, 36), !busy && choices.len > 0)
					rows << button('component_new_profile_' + alias, '新建…', width - 92, y + 24, 92, false, !busy)
					y += 72
					continue
				}
				rows << label('component_variable_label_' + name, name, 0, y, width, 12, workbench_colors.muted)
				rows << ui.Element{...input('component_variable_' + name, app.component_variable_values[name],
					'目标环境变量值', 0, y + 24, width, !busy), secure: true}
				y += 72
			}
			if app_variables.deployment_input_too_large(app.component_variable_values) {
				rows << label('component_variable_limit', '变量内容合计不得超过 8 KB。', 0, y, width, 12, workbench_colors.muted)
				y += 30
			}
		}
		for i, file in changed {
			if i >= 40 {
				rows << label('component_more', '其余 ${changed.len - 40} 个文件随应用一起安装。', 0, y, width, 12, workbench_colors.muted)
				y += 30
				break
			}
			rows << label('component_change_${i}', (if file.action == 'add' {
				'新增 · '
            } else if file.action == 'delete' {
                '删除 · '
			} else {
				'更新 · '
			}) + file.path, 0, y, width, 12, workbench_colors.ink)
			y += 28
		}
		rows << button('component_commit', if editing_routes {'发布路由'} else if app.component_deploy {'部署并应用'} else if app.component_installation_id != '' {'更新并应用'} else {'安装并应用'}, 0, y + 16, 160, true, !busy && !app.component_target_missing() && app.component_variables_ready())
		y += 74
	}
	return rows
}

fn (app &Workshop) component_has_frontend_build() bool {
	if app.component_deploy { return host.has_frontend_build(app.component_deploy_source.workdir) }
	if app.component_file == '' { return false }
	return host.has_frontend_build(os.dir(os.real_path(app.component_file)))
}

fn (app &Workshop) component_feedback() (string, string, string) {
	if app.component_target != '' && app.component_target_missing() {
		return '目标配置文件缺失', host.component_target_missing, 'warning'
	}
	if app.component_error != '' { return if app.component_deploy { '无法继续部署' } else if app.component_installation_id != '' {'无法继续更新'} else {'无法继续安装'}, app.component_error, 'danger' }
	if app.component_sequence == 0 { return '', '', '' }
	remote := app.component_remote()
	result := if remote {
		app.server_snapshot.component_result
	} else {
		app.snapshot.component_result
	}
	if remote && app.component_action == 'install' {
		for status in app.server_snapshot.deployments {
			if status.id != app.component_operation_id { continue }
			return host.application_deployment_title(status), if status.error != '' {
				host.application_deployment_hint(status.error)
			} else if status.phase == 'completed' {
				'本次应用安装已完成，目标运行环境的配置已生效。'
			} else {
				'本次安装正在远端执行，正在等待运行环境确认。'
			}, if status.phase == 'completed' {
				'good'
			} else if status.phase in ['failed', 'rolled_back', 'rollback_failed'] {
				'warning'
			} else {
				'info'
			}
		}
	}
	if remote && !app.server_snapshot.connected {
		return '连接已断开', '重新连接后查看本次操作结果；不会重复提交安装。', 'warning'
	}
	if result.sequence != app.component_sequence || result.target != app.component_target {
		return if app.component_action == 'install' {
			'正在安装应用'
		} else {
			'正在检查安装预览'
		}, '请等待本次操作完成。', 'info'
	}
	if result.error { return '本次操作未完成', result.message, 'danger' }
	if app.component_action == 'preview' {
		if !app.component_preview_ready() {
			return '预览已失效', '请重新预览当前应用的安装改动。', 'warning'
		}
		if app.gateway_editor.revision != '' {return '预览检查通过','请核对下方路由变更。发布时目标运行环境会短暂重启。','info'}
		if app.component_deploy { return '预览检查通过', '请核对目标运行环境和文件变更，再提交部署。', 'info' }
		return '预览检查通过', if app.component_installation_id != '' {'尚未更新。请核对下方文件变更，再点击“更新并应用”。'} else {'尚未安装。请核对下方文件变更，再点击“安装并应用”。'}, 'info'
	}
	if remote {
		return '安装请求已提交', '正在等待本次安装结果。', 'info'
	}
	return if app.component_installation_id != '' {'应用更新完成'} else {'应用安装完成'}, if app.snapshot.phase == .running {
		'应用代码与 include 已写入，运行环境已重新启动。'
	} else {
		'应用代码与 include 已写入，启动运行环境后加载。'
	}, 'good'
}

fn (app &Workshop) active_component_preview() host.ApplicationDeploymentPreview {
	return if app.component_remote() {
		app.server_snapshot.deployment_preview
	} else {
		app.snapshot.component_preview
	}
}

fn (app &Workshop) component_variables_ready() bool {
	app_variables.validate_deployment_input(app.active_component_preview().missing_variables,
		app.component_variable_values) or { return false }
	return true
}

fn (app &Workshop) component_preview_ready() bool {
	preview := app.active_component_preview()
	result := if app.component_remote() {
		app.server_snapshot.component_result
	} else {
		app.snapshot.component_result
	}
	return app.component_action == 'preview' && app.component_sequence > 0 && result.sequence == app.component_sequence && result.target == app.component_target && !result.error && result.action == 'preview' && result.preview_id == preview.id && preview.id != '' && preview.id != app.component_preview_before && app.component_prepared_name != '' && (app.component_prepared_file != '' || app.gateway_editor.revision != '') && app.component_prepared_name == app.component_name && app.component_prepared_file == app.component_file
}

fn (mut app Workshop) reset_component_preview() {
	app.component_variable_values.clear()
	app.component_error = ''
	app.component_sequence = 0
	app.component_selection_applied = false
	app.component_action = ''
	app.component_operation_id = ''
	app.component_prepared_name = ''
	app.component_prepared_file = ''
}

fn (mut app Workshop) apply_completed_component_selection() {
	if app.component_deploy || !app.component_new || app.component_action != 'install' || app.component_selection_applied {
		return
	}
	_, _, tone := app.component_feedback()
	if tone == 'good' {
		app.workspace_application = if app.component_template=='gateway' {'builtin:'+app.component_name} else {app.component_name}
		app.component_selection_applied = true
	}
}
