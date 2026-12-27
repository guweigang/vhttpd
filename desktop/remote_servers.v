module main

import host
import ui

fn (app &Workshop) server_form() host.RemoteServer {
	transport := if app.remote_transport == 'relay' { 'relay' } else { 'ssh' }
	return host.RemoteServer{
		id:            app.remote_id
		name:          app.remote_name.trim_space()
		transport:     transport
		ssh_host:      app.remote_host.trim_space()
		ssh_user:      app.remote_user.trim_space()
		ssh_port:      app.remote_port.int()
		identity_file: app.remote_identity
		auth_method:   app.remote_auth
		relay_url:     app.remote_relay_url.trim_space()
		relay_id:      if app.remote_relay_id.trim_space() != '' { app.remote_relay_id.trim_space() } else { 'workbench' }
		relay_token:   app.remote_relay_token.trim_space()
	}
}

fn (mut app Workshop) select_server(server host.RemoteServer) {
	if app.remote_servers.any(it.id == server.id) && !app.returning_to_server_workspace(server.id) {
		app.set_environment(server.id)
	}
	app.load_server_form(server)
}

fn (app &Workshop) returning_to_server_workspace(server_id string) bool {
	return app.show_servers && app.workspace_server_return_id != '' && app.environment_id == server_id
}

fn (app &Workshop) server_page_selected() bool {
	return app.show_remote && app.show_servers && !app.show_development && !app.show_shared_relays
		&& !app.show_component_install && !app.show_deployment
}

fn (mut app Workshop) load_server_form(server host.RemoteServer) {
	if app.remote_id != server.id {
		app.server_runtime_selection = ''
		app.server_upgrade_project = ''
		app.relay_target_env_id = ''
	}
	app.restore_server_session(server.id)
	app.remote_id = server.id
	app.remote_name = server.name
	app.remote_transport = if server.is_relay() { 'relay' } else { 'ssh' }
	app.remote_host = server.ssh_host
	app.remote_user = server.ssh_user
	app.remote_port = if server.ssh_port == 0 { '' } else { server.ssh_port.str() }
	app.remote_auth = if server.auth_method != '' { server.auth_method } else { 'key' }
	app.remote_identity = server.identity_file
	app.remote_relay_url = server.relay_url
	app.remote_relay_id = if server.relay_id != '' { server.relay_id } else { 'workbench' }
	app.remote_relay_token = server.relay_token
	app.remote_password = ''
	app.remote_message = ''
}

fn (mut app Workshop) restore_server_session(id string) {
	if app.server_snapshot.server_id == id { return }
	app.server_snapshot = app.server_sessions[id] or { host.ServerSnapshot{server_id: id} }
	app.server_busy = app.server_snapshot.busy
}

fn (app &Workshop) viewed_server_id() string {
	if app.show_servers || app.component_deploy_connection_active() { return app.remote_id }
	if app.show_runtime && app.runtime_server_id != '' { return app.runtime_server_id }
	if app.environment_id != '' && !app.environment_id.starts_with('profile:') { return app.environment_id }
	return app.server_snapshot.server_id
}

fn (mut app Workshop) remember_server_session(id string, status host.ServerSnapshot) {
	previous := app.server_sessions[id]
	if status.sequence < previous.sequence { return }
	app.receive_remote_catalog_install(id, status)
	if previous.connected && previous.control_path != ''
		&& (!status.connected || previous.control_path != status.control_path) {
		$if macos { C.vhttpd_ssh_terminal_disconnect(previous.control_path.str) }
		select {
			app.remote_worker.commands <- host.RemoteCommand{action: .disconnect_host,
				profile: host.RemoteProfile{server_id: id}, control_path: previous.control_path} {}
			else {}
		}
	}
	app.server_sessions[id] = status
}

fn (mut app Workshop) receive_server_sessions(update host.ServerSnapshot) ?host.ServerSnapshot {
	if update.sessions.len == 0 {
		app.remember_server_session(update.server_id, update)
		if app.viewed_server_id() in ['', update.server_id] { return update }
		return none
	}
	mut discovery_changed := false
	for id, status in update.sessions {
		if id != app.viewed_server_id() && id != '' && status.discovery_revision != app.server_sessions[id].discovery_revision {
			discovery_changed = true
		}
		app.remember_server_session(id, status)
		if status.mcp_relay_catalog_serial > app.development_relay_catalog_serials[id] {
			app.development_relay_catalog_serials[id] = status.mcp_relay_catalog_serial
			app.shared_relays = host.load_shared_relays() or { app.shared_relays }
		}
	}
	if discovery_changed { app.reload_remote_profiles() }
	if global_status := app.server_sessions[''] {
		if global_status.mcp_registered_host.id != ''
			&& !app.remote_servers.any(it.id == global_status.mcp_registered_host.id) {
			app.remote_servers = host.load_remote_servers() or { app.remote_servers }
		}
	}
	id := app.viewed_server_id()
	if id != '' { return app.server_sessions[id] or { return none } }
	return if app.environment_id == '' { app.server_sessions[''] } else { none }
}

fn (mut app Workshop) server_command(action host.ServerAction, archive string) {
	next := app.server_sequence + 1
	runtime_id := if action == .create { app.selected_create_runtime() } else { app.selected_server_runtime() }
	command := host.ServerCommand{initialize_environment: action == .install && !app.runtime_create_open && app.server_snapshot.projects.len == 0, sequence: next, action: action, server: app.server_form(), password: if action == .connect { app.remote_password } else { '' },
		host_key_id: app.server_snapshot.host_key.id, archive: archive, release_tag: if action == .install { app.runtime_selected_tag } else { '' }, name: app.server_instance_name.trim_space(),
		project_id: app.server_upgrade_project, runtime_id: runtime_id, template: host.project_templates()[app.server_template].id, web_port: app.server_web_port.int(), admin_port: app.server_admin_port.int()}
	select {
		app.server_worker.commands <- command {
			app.server_sequence = next
			if action in [.install, .create, .upgrade] {
				app.runtime_operation_sequence = next
				app.runtime_operation_server = app.runtime_server_id
				app.runtime_operation_install = action == .install
				app.runtime_form_error = ''
				if action == .upgrade { app.runtime_upgrade_before = app.server_snapshot.upgrades.map(it.id) }
			}
			if action == .connect { app.remote_password = '' }
			if action in [.connect, .install, .create, .upgrade, .inspect] { app.server_busy = true }
			app.remote_message = ''
		}
		else { app.remote_message = '操作正在处理中，请稍候。' }
	}
}

fn (mut app Workshop) poll_server() {
	select {
		update := <-app.server_worker.snapshots {
			status := app.receive_server_sessions(update) or { return }
			if status.sequence < app.server_snapshot.sequence
				|| (app.server_busy && status.sequence < app.server_sequence) { return }
			discovered := status.discovery_revision != app.server_snapshot.discovery_revision
			completed := !status.busy && (app.server_busy || app.server_snapshot.busy || (status.connected && !app.server_snapshot.connected))
			if completed || discovered { app.reload_remote_profiles() }
			app.server_snapshot = status
			app.prefill_runtime_create()
			app.sync_component_deploy_connection()
			app.receive_application_variables(status.application_variables)
			if app.shared_catalog_pending && !status.busy {
				app.shared_catalog_pending = false
				if app.shared_scope == app.environment_id {app.shared_message = if app.shared_picker && !status.error { '' } else { status.message }}
				if !status.error && app.shared_scope == app.environment_id && app.show_shared_relays {app.select_initial_shared_relay()}
			}
			// The worker emits completion after each blocking operation.
			if !status.busy { app.server_busy = false }
			if app.remote_pending_connect != '' && status.host_key.id != '' && !status.error {
				// First use on another computer must expose the server's trust UI.
				app.select_server(status.server)
				app.show_remote = true
				app.show_servers = true
				app.show_runtime = false
			}
			if !status.busy && app.remote_pending_connect != '' {
				pending := app.remote_pending_connect
				app.remote_pending_connect = ''
				if status.connected && !status.error {
					for profile in app.remote_profiles {
						if profile.id == pending { app.select_remote_profile(profile); app.send_remote(.connect); break }
					}
				} else {
					app.remote_auto_open = ''
					app.remote_snapshot = host.RemoteSnapshot{profile_id: pending, message: status.message}
					app.remote_sessions[pending] = app.remote_snapshot
					app.remote_message = status.message
				}
			} else if discovered && app.show_remote && !app.show_servers && !app.show_runtime && !app.remote_edit_connection && !app.remote_snapshot.connected && !app.remote_snapshot.busy {
				for profile in app.remote_profiles { if profile.id == app.remote_id { app.select_remote_profile(profile); break } }
			}

			if status.created.id != '' && status.created.id != app.server_created_ids[status.server_id] {
				app.server_created_ids[status.server_id] = status.created.id
				app.reload_remote_profiles()
				p := status.created
				if app.show_component_install && app.component_deploy && p.id == app.component_target
					&& p.server_id == app.component_deploy_server {
					return
				}
				app.runtime_create_open = false
				app.runtime_create_selection = ''
				app.set_environment(profile_environment(p))
				app.remote_id = p.id
				app.remote_server_id = p.server_id
				app.remote_name = p.name
				app.remote_host = p.ssh_host
				app.remote_user = p.ssh_user
				app.remote_port = p.ssh_port.str()
				app.remote_admin_port = p.admin_port.str()
				app.remote_auth = p.auth_method
				app.remote_identity = p.identity_file
				app.remote_token = p.token
				app.remote_connected_form = p
				app.remote_connected_forms[p.id] = p
				app.restore_remote_session(p.id)
				app.remote_auto_open = app.remote_id
				app.show_runtime = false
				app.show_remote = true
				app.show_servers = false
				app.remote_sequence++
				app.remote_worker.commands <- host.RemoteCommand{action: .connect, profile: p, control_path: status.control_path, sequence: app.remote_sequence}
				app.server_command(.inspect, '')
				app.remote_message = ''
			}
		}
		else {}
	}
}

fn (app &Workshop) selected_server_runtime() string {
	if app.server_snapshot.runtimes.any(it.id == app.server_runtime_selection) { return app.server_runtime_selection }
	for project in app.managed_runtime_projects() {
		if project.id == app.selected_upgrade_project() && app.server_snapshot.runtimes.any(it.id == project.runtime_id) { return project.runtime_id }
	}
	if app.server_snapshot.runtimes.len == 1 { return app.server_snapshot.runtimes[0].id }
	return ''
}

fn (app &Workshop) selected_create_runtime() string {
	if app.server_snapshot.runtimes.any(it.id == app.runtime_create_selection) {
		return app.runtime_create_selection
	}
	if app.server_snapshot.runtimes.len == 1 { return app.server_snapshot.runtimes[0].id }
	return ''
}

fn (mut app Workshop) open_runtime_create() {
	if app.runtime_create_open { return }
	app.runtime_create_selection = app.selected_server_runtime()
	app.runtime_create_open = true
	app.runtime_create_needs_defaults = true
	app.server_instance_name = ''
	app.server_web_port = ''
	app.server_admin_port = ''
	app.runtime_form_error = ''
	app.prefill_runtime_create()
}

fn suggested_environment_port(preferred int, used map[int]bool) int {
	min_port := 1024
	port_count := 65535 - min_port + 1
	for offset in 0 .. port_count {
		port := min_port + (preferred - min_port + offset) % port_count
		if port !in used { return port }
	}
	return 0
}

fn (mut app Workshop) prefill_runtime_create() {
	state := app.server_snapshot
	if !app.runtime_create_open || !app.runtime_create_needs_defaults || !state.connected
		|| state.busy || state.discovery_revision == 0 || state.server_id != app.runtime_server_id { return }

	mut names := state.creation_names.clone()
	mut ports := map[int]bool{}
	for port in state.creation_ports { ports[port] = true }
	for project in state.projects {
		names << project.name
		ports[project.admin_port] = true
	}
	for profile in app.remote_profiles {
		if profile.server_id == state.server_id {
			names << profile.name
			ports[profile.admin_port] = true
		}
	}
	base_name := 'my-vhttpd'
	mut name := base_name
	mut suffix := 2
	for names.contains(name) {
		name = '${base_name}-${suffix}'
		suffix++
	}

	admin := suggested_environment_port(2018, ports)
	ports[admin] = true
	web := suggested_environment_port(19881, ports)
	app.server_instance_name = name
	app.server_admin_port = if admin > 0 { admin.str() } else { '' }
	app.server_web_port = if web > 0 { web.str() } else { '' }
	app.runtime_create_needs_defaults = false
}

fn (app &Workshop) can_upgrade_selected_project() bool {
 if app.runtime_create_open { return false }
 if app.server_snapshot.server_id != app.runtime_server_id || app.server_snapshot.server != app.server_form() || app.server_busy || app.server_snapshot.busy || !app.server_snapshot.connected || app.server_snapshot.upgrades.any(!it.finished()) || app.deployment_running() { return false }
 selected := app.managed_runtime_projects().filter(it.id == app.selected_upgrade_project())
 return selected.len == 1 && selected[0].runtime_id != '' && app.selected_server_runtime() != '' && selected[0].runtime_id != app.selected_server_runtime() && selected[0].config_path == app.server_snapshot.root + '/instances/' + selected[0].name + '/vhttpd.toml'
}

fn (mut app Workshop) handle_server_event(event string) bool {
 if event == 'server_upgrade_environment' {
  if !app.runtime_create_open && !app.server_busy && !app.server_snapshot.busy {
   for project in app.managed_runtime_projects() { if project.name == ui.text(event) {app.server_upgrade_project=project.id;app.server_runtime_selection='';app.runtime_history_open=false;app.runtime_operation_sequence=0;app.runtime_form_error='';break} }
  }
  return true
 }
 if event == 'runtime_history_toggle' { app.runtime_history_open = !app.runtime_history_open; return true }
	if event == 'runtime_create_open' { app.open_runtime_create(); return true }
	if event == 'runtime_create_back' {
		app.runtime_create_open = false
		app.runtime_create_selection = ''
		app.runtime_form_error = ''
		app.runtime_operation_sequence = 0
		return true
	}
 if event.starts_with('server_upgrade_project_') {
  if !app.server_busy && !app.server_snapshot.busy { app.server_upgrade_project = event.all_after('server_upgrade_project_') }
  return true
 }
 if event == 'server_upgrade' {
  if !app.can_upgrade_selected_project() { return true }
  project := app.managed_runtime_projects().filter(it.id == app.selected_upgrade_project())[0]
  target := app.server_snapshot.runtimes.filter(it.id == app.selected_server_runtime())[0]
  previous := app.server_snapshot.runtimes.filter(it.id == project.runtime_id)
  previous_label := if previous.len == 1 { previous[0].label() } else { '当前运行包' }
  if ui_confirm_action('切换运行环境版本', project.name + ' 将从 ' + previous_label + ' 切换到 ' + target.label() + '。该环境内全部应用会短暂停机；先校验完整配置，失败时自动恢复原运行包。', '切换版本', true) { app.server_upgrade_project=project.id; app.server_command(.upgrade, '') }
  return true
 }

	if event.starts_with('server_runtime_choice_') {
		id := event.all_after('server_runtime_choice_')
		if !app.server_busy && !app.server_snapshot.busy && !app.server_snapshot.upgrades.any(!it.finished()) && app.server_snapshot.runtimes.any(it.id == id) {
			if app.runtime_create_open {
				app.runtime_create_selection = id
			} else {
				app.server_runtime_selection = id
			}
			app.runtime_operation_sequence = 0
			app.runtime_form_error = ''
		}
		return true
	}

	if event in ['server_home', 'server_back'] {
		app.remote_instances_return_to_servers = false
		app.reload_remote_profiles()
		was_servers := app.show_servers
		app.show_remote = true
		app.show_servers = true
		app.show_runtime = false
		app.show_shared_relays = false
		if !app.server_busy && !app.server_snapshot.busy && (!was_servers || app.remote_id == '') {
			mut selected := false
			for server in app.remote_servers { if server.id == app.environment_id { app.select_server(server); selected = true; break } }
			if !selected { if app.remote_servers.len > 0 { app.select_server(app.remote_servers[0]) } else { app.select_server(host.RemoteServer{}) } }
		}
		return true
	}
	if event.starts_with('runtime_target_') {
		if !app.can_switch_environment() { return true }
		app.set_environment(event.all_after('runtime_target_'))
		for server in app.remote_servers { if server.id == app.environment_id { app.select_server(server) } }
		app.show_runtime_downloads = false
		app.runtime_selected_tag = ''
		return true
	}
	if event == 'server_instances' {
		if !app.server_busy && !app.server_snapshot.busy {
			app.show_servers = false
			app.workspace_server_return_id = ''
			app.remote_instances_return_to_servers = true
			app.remote_edit_connection = false
			app.remote_edit_return_id = ''
			app.remote_id = ''
			app.remote_server_id = ''
			app.remote_password = ''
		}
		return true
	}
	if !event.starts_with('server_') { return false }
	$if macos {
		if event == 'server_terminal_open' {
			state := app.server_snapshot
			if app.show_servers && !app.server_busy && !state.busy && state.connected
				&& state.control_path != '' && app.server_form() == state.server {
				server := state.server
				address := if server.ssh_user == '' { server.ssh_host } else { '${server.ssh_user}@${server.ssh_host}' }
				title := ui_text('SSH 终端') + ' · ' + address
				if C.vhttpd_ssh_terminal_open(state.control_path.str, server.ssh_host.str, server.ssh_user.str,
					server.ssh_port, title.str, int(workbench_language == 'en')) == 0 {
					app.remote_message = ui_text('无法加载 SSH 终端资源。')
				}
			}
			return true
		}
	}
	if event == 'server_disconnect' { app.server_command(.disconnect, ''); app.remote_password = ''; return true }
	if event == 'server_cancel' { select { app.server_worker.job.cancel <- true {} else {} }; return true }
	if event == 'server_trust' { app.server_command(.trust, ''); return true }
	if app.server_busy || app.server_snapshot.busy { return true }
	match event {
		'server_new' {
			app.select_server(host.RemoteServer{id: host.new_remote_id() or { return true }})
		}
		'server_transport_ssh', 'server_transport_relay' {
			if app.server_snapshot.server_id == app.remote_id && app.server_snapshot.connected { return true }
			transport := if event == 'server_transport_relay' { 'relay' } else { 'ssh' }
			if transport == app.remote_transport { return true }
			app.remote_transport = transport
			if transport == 'relay' && app.remote_relay_id == '' { app.remote_relay_id = 'workbench' }
			app.remote_message = ''
		}
		'server_name' { app.remote_name = ui.text(event) }
		'server_host' { app.remote_host = ui.text(event) }
		'server_user' { app.remote_user = ui.text(event) }
		'server_port' { app.remote_port = ui.text(event) }
		'server_relay_url' { app.remote_relay_url = ui.text(event) }
		'server_relay_id' { app.remote_relay_id = ui.text(event) }
		'server_relay_token' { app.remote_relay_token = ui.text(event) }
		'server_relay_var_key' { app.relay_target_var_key = ui.text(event) }
		'server_relay_var_value' { app.relay_target_var_value = ui.text(event) }
		'server_relay_var_secret_toggle' { app.relay_target_var_secret = !app.relay_target_var_secret }
		'server_relay_pick_dir' {
			dirs := ui.open_folder_dialog(title: ui_text('选择要部署的本地业务目录'))
			if dirs.len > 0 { app.relay_target_source_dir = dirs[0] }
		}
		'server_relay_prepare' {
			env_id := app.selected_relay_env_id()
			if env_id == '' || app.relay_target_source_dir.trim_space() == '' {
				app.remote_message = '请先选择目标环境和本地业务目录。'
				return true
			}
			app.send_relay_target_command(host.ServerCommand{
				action:           .relay_deploy_prepare
				server:           app.server_form()
				relay_env_id:     env_id
				relay_source_dir: app.relay_target_source_dir.trim_space()
			})
		}
		'server_relay_commit' {
			preview := app.server_snapshot.relay_preview
			if preview.deployment_id != '' && ui_confirm_action('确认零停机发布', '将把预检通过的版本发布到托管环境 ' + preview.env_id + '（不重启宿主 vhttpd）。', '发布', false) {
				app.send_relay_target_command(host.ServerCommand{
					action:              .relay_deploy_commit
					server:              app.server_form()
					relay_env_id:        preview.env_id
					relay_deployment_id: preview.deployment_id
					relay_note:          'workbench-relay-deploy'
				})
			}
		}
		'server_relay_vars_refresh' {
			env_id := app.selected_relay_env_id()
			if env_id != '' {
				app.send_relay_target_command(host.ServerCommand{ action: .relay_vars_list, server: app.server_form(), relay_env_id: env_id })
			}
		}
		'server_relay_var_save' {
			env_id := app.selected_relay_env_id()
			if env_id != '' && app.relay_target_var_key.trim_space() != '' {
				app.send_relay_target_command(host.ServerCommand{
					action:           .relay_vars_upsert
					server:           app.server_form()
					relay_env_id:     env_id
					relay_var_key:    app.relay_target_var_key.trim_space()
					relay_var_value:  app.relay_target_var_value
					relay_var_secret: app.relay_target_var_secret
				})
				app.relay_target_var_value = ''
			}
		}
		'server_relay_logs_refresh' {
			env_id := app.selected_relay_env_id()
			if env_id != '' {
				app.send_relay_target_command(host.ServerCommand{ action: .relay_target_logs, server: app.server_form(), relay_env_id: env_id })
			}
		}
		'server_relay_releases_refresh' {
			env_id := app.selected_relay_env_id()
			if env_id != '' {
				app.send_relay_target_command(host.ServerCommand{ action: .relay_releases, server: app.server_form(), relay_env_id: env_id })
			}
		}
		'server_password' { app.remote_password = ui.text(event) }
		'server_key' { app.remote_auth = 'key'; app.remote_password = '' }
		'server_password_mode' { app.remote_auth = 'password'; app.remote_password = '' }
		'server_identity' { files := ui.open_file_dialog(title: ui_text('选择 SSH 私钥')); if files.len > 0 { app.remote_identity = files[0] } }
		'server_identity_clear' { app.remote_identity = '' }
		'server_save', 'server_connect' {
			if app.remote_transport != 'relay' && app.remote_port != '' && !app.remote_port.bytes().all(it.is_digit()) { app.remote_message = 'SSH 端口请填写数字。'; return true }
			s := app.server_form()
			s.validate() or { app.remote_message = err.msg(); return true }
			if event == 'server_connect' && !s.is_relay() && s.auth_method == 'password' { host.validate_ssh_password(app.remote_password) or { app.remote_message = err.msg(); return true } }
			mut items := app.remote_servers.filter(it.id != s.id)
			items << s
			host.save_remote_servers(items) or { app.remote_message = err.msg(); return true }
			app.remote_servers = items
			if (!app.show_component_install || !app.component_deploy) && !app.returning_to_server_workspace(s.id) { app.set_environment(s.id) }
			app.remote_message = if s.is_relay() { 'Relay 远端目标已保存。' } else { '服务器已保存。连接后可在运行环境中安装运行包并创建实例。' }
			if event == 'server_connect' { app.server_command(.connect, '') }
		}
		'server_delete' {
			if !ui_confirm_action('移除服务器', '仅移除本机服务器记录；远端运行包、实例和已保存的实例连接继续保留。', '移除', true) { return true }
			items := app.remote_servers.filter(it.id != app.remote_id)
			host.save_remote_servers(items) or { app.remote_message = err.msg(); return true }
			if app.server_snapshot.server_id == app.remote_id { app.server_command(.disconnect, '') }
			app.remote_servers = items
			if !app.environment_choices().any(it.id == app.environment_id) { app.set_environment('') }
			app.select_server(host.RemoteServer{})
		}
		'server_runtime' {
			if !app.server_snapshot.connected || app.server_form() != app.server_snapshot.server {
				app.remote_message = '请先保存并连接这台服务器，再管理运行环境。'
				return true
			}
			app.set_environment(app.remote_id)
			app.show_runtime_downloads = false
			app.show_remote = false
			app.show_runtime = true
		}
		'server_go_connect' {
			for s in app.remote_servers { if s.id == app.runtime_server_id { app.select_server(s) } }
			app.show_runtime = false
			app.show_remote = true
			app.show_servers = true
		}
		'server_refresh' { app.reload_remote_profiles(); app.server_command(.inspect, '') }
		'server_install' { app.open_runtime_downloads() }
		'server_package' {
			files := ui.open_file_dialog(title: ui_text('选择官方 CI 的 vhttpd-linux-*.tar.gz（旁边需有同名 .sha256）'))
			if files.len > 0 { app.server_command(.install, files[0]) }
		}
		'server_instance_name' { app.server_instance_name = ui.text(event) }
		'server_web_port' { app.server_web_port = ui.text(event) }
		'server_admin_port' { app.server_admin_port = ui.text(event) }
		'server_template_environment' { app.server_template = 2 }
		'server_template_http' { app.server_template = 0 }
		'server_template_api' { app.server_template = 1 }
		'server_create' {
			if !app.runtime_create_open || app.selected_create_runtime() == '' || app.server_busy || app.server_snapshot.busy { return true }
			if !app.server_web_port.bytes().all(it.is_digit()) || !app.server_admin_port.bytes().all(it.is_digit()) { app.runtime_form_error = '监听和 Admin 端口请填写数字。'; return true }
			app.server_command(.create, '')
		}
		else {
			if event.starts_with('server_select_') {
				for s in app.remote_servers { if s.id == event.all_after('server_select_') { app.select_server(s) } }
			} else if event.starts_with('server_relay_env_') {
				app.relay_target_env_id = event.all_after('server_relay_env_')
				app.send_relay_target_command(host.ServerCommand{ action: .relay_releases, server: app.server_form(), relay_env_id: app.relay_target_env_id })
			} else if event.starts_with('server_relay_rollback_') {
				rel_id := event.all_after('server_relay_rollback_')
				env_id := app.selected_relay_env_id()
				if env_id != '' && rel_id != '' && ui_confirm_action('确认回滚版本', '将把托管环境 ' + env_id + ' 回滚到版本 ' + rel_id + '。', '回滚', true) {
					app.send_relay_target_command(host.ServerCommand{ action: .relay_rollback, server: app.server_form(), relay_env_id: env_id, relay_release_id: rel_id })
				}
			}
		}
	}
	return true
}

fn remote_servers_view(app &Workshop, width f64) []ui.Element {
	list_width := if width >= 620 { 174.0 } else { 144.0 }
	detail_x := list_width + 24
	mut back_title := ui_text('返回运行环境')
	for profile in app.remote_profiles {
		if profile.id == app.workspace_server_return_id {
			caption := ui_text('返回到 ') + profile.name
			if workbench_label_width(caption, ui.TextStyle{size: 14, font_family: workbench_ui_font}) <= 136 {
				back_title = caption
			}
			break
		}
	}
	mut rows := [label('server_title', '远端服务器', 0, 26, width - 172, 24, workbench_colors.ink),
		label('server_intro', '连接服务器 → 安装运行包 → 创建运行环境', 0, 62, width, 12, workbench_colors.muted),
		back_button('remote_close', back_title, width - 160, 26, 160, true)]
	busy := app.server_busy || app.server_snapshot.busy
	mut selector := [button('server_new', '+ 添加服务器', 10, 10, list_width - 20, false, !busy)]
	if app.remote_servers.len > 0 {
		items := app.remote_servers.map(ui.ListItem{id: 'server_select_' + it.id, title: it.name,
			description: if app.server_sessions[it.id].connected { ui_text('已连接') } else { '' }, enabled: !busy})
		if list := workbench_item_list('workbench_list_servers', ui_text('远端服务器'),
			ui.rect(6, 58, list_width - 12, 335), items, 'server_select_' + app.remote_id) {
			selector << list
		}
	}
	selector << button('server_instances', '已运行实例…', 10, 410, list_width - 20, false, !busy)
	rows << ui.view('server_selector', ui.rect(0, 106, list_width, 460), ui.BoxStyle{bg: workbench_colors.sidebar, radius: 8}, selector)
	detail := server_detail_view(app, width - detail_x)
	rows << ui.view('server_detail', ui.rect(detail_x, 106, width - detail_x, elements_height(detail)), ui.BoxStyle{transparent: true}, detail)
	return rows
}

fn (app &Workshop) selected_relay_env_id() string {
	if app.relay_target_env_id != '' && app.server_snapshot.relay_environments.any(it.env_id == app.relay_target_env_id) {
		return app.relay_target_env_id
	}
	if app.server_snapshot.relay_environments.len > 0 {
		return app.server_snapshot.relay_environments[0].env_id
	}
	return ''
}

fn (mut app Workshop) send_relay_target_command(cmd host.ServerCommand) {
	next := app.server_sequence + 1
	command := host.ServerCommand{ ...cmd, sequence: next }
	select {
		app.server_worker.commands <- command {
			app.server_sequence = next
			app.server_busy = true
			app.remote_message = ''
		}
		else { app.remote_message = '操作正在处理中，请稍候。' }
	}
}

fn server_detail_view(app &Workshop, width f64, connection_only ...bool) []ui.Element {
	deployment_connection := connection_only.len > 0 && connection_only[0]
	if app.remote_id == '' {
		return [label('server_empty_title', '先添加一台远端目标', 0, 18, width, 20, workbench_colors.ink),
			ui.label('server_empty_help', '支持 SSH 服务器或鉴权 Relay 远端目标。\n选择协议并保存连接后即可管理运行环境或部署托管应用。', ui.rect(0, 60, width, 90), ui.TextStyle{size: 13, color: workbench_colors.muted, lines: 4})]
	}
	state := app.server_snapshot
	active := state.server_id == app.remote_id
	busy := app.server_busy || state.busy
	is_relay := app.remote_transport == 'relay'
	session_connected := active && state.connected
	connected := session_connected && app.server_form() == state.server
	status_visible := connected && !deployment_connection && !is_relay && state.supports_host_metrics()
	mut terminal_visible := false
	$if macos {
		terminal_visible = connected && !deployment_connection && !is_relay && state.host_key.id == ''
	}
	status_width := if status_visible { 92.0 } else { 0.0 }
	terminal_width := if terminal_visible { 145.0 } else { 0.0 }
	gap := if terminal_visible && status_visible { 10.0 } else { 0.0 }
	title_width := if status_visible || terminal_visible { width - status_width - terminal_width - gap - 12 } else { width }
	mut rows := [label('server_detail_title', if app.remote_servers.any(it.id == app.remote_id) { app.remote_name } else { ui_text('添加远端目标') }, 0, 0, title_width, 20, workbench_colors.ink)]
	if terminal_visible {
		rows << button('server_terminal_open', '打开 SSH 终端…', width - terminal_width - status_width - gap, 0, terminal_width, false, !busy && state.control_path != '')
	}
	if status_visible {
		rows << button('server_metrics_open', '状态', width - status_width, 0, status_width, false, !busy)
	}
	if active && state.host_key.id != '' {
		rows << state_notice('server_fingerprint', '首次连接 · 核对主机指纹', app.remote_host + '\n' + state.host_key.algorithm + '\n' + state.host_key.fingerprint, ui.rect(0, 44, width, 145), 'warning')
		rows << ui.label('server_fingerprint_help', '通过管理员或可信渠道核对后再信任。取消不会保存信任记录。', ui.rect(0, 204, width, 54), ui.TextStyle{size: 12, color: workbench_colors.muted, lines: 3})
		rows << button('server_trust', '信任并继续', 0, 274, 135, true, true)
		rows << button('server_disconnect', '取消', 147, 274, 75, false, true)
		return rows
	}
	// The transport selects the entire form, including its connection status.
	can_switch := !busy && !session_connected
	protocols := [
		ui.TabBarItem{id: 'ssh', label: 'SSH', action_id: 'server_transport_ssh', enabled: can_switch},
		ui.TabBarItem{id: 'relay', label: 'Relay', action_id: 'server_transport_relay', enabled: can_switch},
	]
	tab_height := ui.tab_bar_height(.segmented, .medium)
	tab_width := if width < 340 { 164.0 } else { 196.0 }
	rows << ui.label('server_transport_label', '连接协议', ui.rect(0, 46, width - tab_width - 12, tab_height),
		ui.TextStyle{size: 13, color: workbench_colors.muted, valign: .middle})
	if tabs := workbench_tab_bar('server_transport', ui_text('连接协议'), protocols,
		if is_relay { 'relay' } else { 'ssh' }, ui.rect(width - tab_width, 46, tab_width, tab_height), .segmented) {
		rows << tabs
	}
	mut y := 46 + tab_height + 14
	message := if app.remote_message != '' { app.remote_message } else if active { state.message } else { '填写连接信息后，保存并连接。' }
	notice_height := if active && state.error { 100.0 } else { 76.0 }
	rows << state_notice('server_state', if active && state.host_key_changed { '主机指纹变化 · 已阻止连接' } else if busy { '正在连接…' } else if connected { if is_relay { '已通过鉴权 Relay 连接' } else { '已连接 · 下一步准备运行环境' } } else if active && state.error { '连接未完成' } else if is_relay { 'Relay 远端目标（Token 鉴权）' } else { 'SSH 连接' }, message, ui.rect(0, y, width, notice_height), if active && state.host_key_changed { 'danger' } else if active && state.error { 'warning' } else if connected { 'good' } else { 'info' })
	y += notice_height + 18
	half := (width - 14) / 2
	rows << ui.label('server_connection_section', '连接地址', ui.rect(0, y, width, 23), ui.TextStyle{size: 13, bold: true, color: workbench_colors.ink})
	y += 33
	if is_relay {
		rows << label('server_name_label', '显示名称', 0, y, half, 11, workbench_colors.muted)
		rows << label('server_relay_id_label', 'Relay ID', half + 14, y, half, 11, workbench_colors.muted)
		rows << input('server_name', app.remote_name, '例如：云托管环境', 0, y + 20, half, !busy)
		rows << input('server_relay_id', app.remote_relay_id, 'workbench', half + 14, y + 20, half, !busy)
		y += 73
		rows << label('server_relay_url_label', 'Relay 地址 (wss://...)', 0, y, width, 11, workbench_colors.muted)
		rows << input('server_relay_url', app.remote_relay_url, 'wss://cloud.example.com/relay', 0, y + 20, width, !busy)
		y += 73
		rows << ui.label('server_auth_heading', '登录方式', ui.rect(0, y, width, 23), ui.TextStyle{size: 13, bold: true, color: workbench_colors.ink})
		y += 31
		rows << label('server_relay_token_label', 'Access Token', 0, y, width, 11, workbench_colors.muted)
		rows << ui.Element{...input('server_relay_token', app.remote_relay_token, '粘贴平台签发的 Access Token', 0, y + 20, width, !busy), secure: true}
		y += 80
	} else {
		rows << label('server_name_label', '显示名称', 0, y, half, 11, workbench_colors.muted)
		rows << label('server_host_label', 'SSH 主机', half + 14, y, half, 11, workbench_colors.muted)
		rows << input('server_name', app.remote_name, '例如：测试环境', 0, y + 20, half, !busy)
		rows << input('server_host', app.remote_host, 'IP 或 Host 别名', half + 14, y + 20, half, !busy)
		y += 73
		rows << label('server_user_label', '用户（可选）', 0, y, half, 11, workbench_colors.muted)
		rows << label('server_port_label', '端口（可选）', half + 14, y, half, 11, workbench_colors.muted)
		rows << input('server_user', app.remote_user, '沿用 SSH 配置', 0, y + 20, half, !busy)
		rows << input('server_port', app.remote_port, '沿用 SSH 配置', half + 14, y + 20, half, !busy)
		y += 83
		rows << ui.label('server_auth_heading', '登录方式', ui.rect(0, y, width, 23), ui.TextStyle{size: 13, bold: true, color: workbench_colors.ink})
		y += 31
		if auth := ssh_auth_choices('server_auth_choices', ui.rect(4, y, width - 8, 36),
			app.remote_auth, !busy, 'server_key', 'server_password_mode') {
			rows << auth
		}
		y += 49
		if app.remote_auth == 'password' {
			rows << ui.Element{...input('server_password', app.remote_password, 'SSH 登录密码', 0, y, width, !busy), secure: true}
			rows << label('server_password_help', '仅本次连接使用，不保存到磁盘。', 0, y + 44, width, 11, workbench_colors.muted)
		} else {
			rows << button('server_identity', '选择私钥…', 0, y, half, false, !busy)
			rows << button('server_identity_clear', '使用 SSH 配置', half + 14, y, half, false, !busy)
			rows << label('server_identity_path', if app.remote_identity == '' { ui_text('使用系统密钥和 ssh-agent。') } else { app.remote_identity }, 0, y + 44, width, 11, workbench_colors.muted)
		}
		y += 86
	}
	if !deployment_connection {
		rows << button('server_save', '保存', 0, y, 75, false, !busy)
	}
	show_disconnect := !deployment_connection && (session_connected || (active && state.busy))
	if show_disconnect {
		rows << button('server_disconnect', if session_connected { '断开连接' } else { '取消连接' },
			width - 165, y, 165, false, true)
	} else {
		rows << button('server_connect', '保存并连接', width - 165, y, 165, true, !busy)
	}
	y += 48
	if !deployment_connection {
		rows << button('server_delete', '移除…', width - 78, y, 78, false, !busy && app.remote_servers.any(it.id == app.remote_id))
		y += 46
	}
	rows << label('server_keyboard_help', if show_disconnect || busy { 'Tab 切换 · Shift+Tab 返回' } else { 'Tab 切换 · Shift+Tab 返回 · Return 连接' },
		0, y, width, 10, workbench_colors.muted)
	if !deployment_connection && session_connected && !is_relay {
		rows << ui.view('server_runtime_divider', ui.rect(0, y + 37, width, 1), ui.BoxStyle{bg: workbench_colors.line}, [])
		rows << button('server_runtime', '管理运行环境 →', width - 165, y + 50, 165, false, connected && !busy)
	}
	if !deployment_connection && connected && is_relay {
		y += 40
		rows << ui.view('relay_workspace_divider', ui.rect(0, y, width, 1), ui.BoxStyle{bg: workbench_colors.line}, [])
		y += 18
		rows << ui.label('relay_envs_title', '托管环境 · 零停机部署', ui.rect(0, y, width - 110, 22), ui.TextStyle{size: 14, bold: true, color: workbench_colors.ink})
		rows << button('server_refresh', '刷新列表', width - 96, y - 4, 96, false, !busy)
		y += 34
		selected_env := app.selected_relay_env_id()
		if state.relay_environments.len == 0 {
			rows << label('relay_envs_empty', '当前账号下尚无托管环境，请在云端控制台创建后刷新。', 0, y, width, 12, workbench_colors.muted)
			y += 28
		} else {
			env_items := state.relay_environments.map(ui.ListItem{
				id:          'server_relay_env_' + it.env_id
				title:       it.project_name + ' / ' + it.env_name
				description: if it.active_release_id != '' { it.active_release_id } else { ui_text('未发布') }
				enabled:     !busy
			})
			env_h := workbench_item_list_height(env_items, 150)
			if list := workbench_item_list('workbench_list_relay_envs', ui_text('托管环境'),
				ui.rect(0, y, width, env_h), env_items, 'server_relay_env_' + selected_env) {
				rows << list
				y += env_h + 12
			}
			for env in state.relay_environments {
				if env.env_id == selected_env {
					rows << label('relay_env_url', 'API 地址：' + env.public_base_url, 0, y, width, 11, workbench_colors.muted)
					y += 24
					break
				}
			}
			if 'deploy' in state.relay_capabilities.capabilities {
				rows << label('relay_dir_label', '本地业务目录：' + if app.relay_target_source_dir != '' { app.relay_target_source_dir } else { '尚未选择' }, 0, y, width, 11, workbench_colors.muted)
				y += 24
				rows << button('server_relay_pick_dir', '选择目录…', 0, y, 120, false, !busy)
				rows << button('server_relay_prepare', '预览并校验部署', 132, y, 150, true, !busy && app.relay_target_source_dir != '')
				y += 46
				if state.relay_preview.deployment_id != '' && state.relay_preview.env_id == selected_env {
					rows << label('relay_preview_summary', '预检通过 · 函数：' + state.relay_preview.functions.join(', ') + ' · 文件：${state.relay_preview.files.len}', 0, y, width, 12, workbench_colors.ink)
					y += 28
					rows << button('server_relay_commit', '确认零停机发布', 0, y, 160, true, !busy)
					y += 46
				}
			}
			if 'rollback' in state.relay_capabilities.capabilities {
				rows << button('server_relay_releases_refresh', '加载历史版本', 0, y, 120, false, !busy)
				rows << button('server_relay_vars_refresh', '加载环境变量', 132, y, 120, false, !busy)
				rows << button('server_relay_logs_refresh', '加载运行日志', 264, y, 120, false, !busy)
				y += 46
				for i, rel in state.relay_releases {
					if i >= 5 { break }
					tag := if rel.active { ' [当前]' } else { '' }
					rows << label('relay_rel_${i}', rel.release_id + tag + ' · ' + rel.functions.join(','), 0, y + 6, width - 92, 11, workbench_colors.ink)
					if !rel.active {
						rows << button('server_relay_rollback_' + rel.release_id, '回滚', width - 80, y, 80, false, !busy)
					}
					y += 36
				}
			}
			if 'vars' in state.relay_capabilities.capabilities {
				rows << label('relay_vars_heading', '环境变量 / 凭据', 0, y + 4, width, 12, workbench_colors.ink)
				y += 26
				rows << input('server_relay_var_key', app.relay_target_var_key, '变量名（如 WECHAT_APP_ID / GREETING）', 0, y, half, !busy)
				rows << input('server_relay_var_value', app.relay_target_var_value, '变量值', half + 14, y, half, !busy)
				y += 42
				rows << button('server_relay_var_secret_toggle', if app.relay_target_var_secret { '密文：开启' } else { '密文：关闭' }, 0, y, 110, false, !busy)
				rows << button('server_relay_var_save', '保存变量', 122, y, 110, true, !busy && app.relay_target_var_key.trim_space() != '')
				y += 44
				for i, v in state.relay_vars {
					if i >= 8 { break }
					rows << label('relay_var_${i}', v.key + ' = ' + if v.configured { v.value_preview } else { '（未配置）' }, 0, y, width, 11, workbench_colors.muted)
					y += 20
				}
			}
			if state.relay_logs_items.len > 0 {
				y += 10
				rows << label('relay_logs_heading', '最近运行日志', 0, y, width, 12, workbench_colors.ink)
				y += 24
				for i, item in state.relay_logs_items {
					if i >= 8 { break }
					rows << label('relay_log_${i}', '${item.function_name} · HTTP ${item.status} · ${item.duration_ms}ms ${item.error_code}', 0, y, width, 11, workbench_colors.muted)
					y += 20
				}
			}
		}
	}
	return rows
}

fn runtime_settings_view(app &Workshop, width f64) []ui.Element {
	list_width := if width >= 620 { 174.0 } else { 144.0 }
	x := list_width + 24
	mut selector := [label('runtime_target_label', '目标主机', 10, 12, list_width - 20, 11, workbench_colors.muted)]
	enabled := app.can_switch_environment()
	mut targets := [ui.ListItem{id: 'runtime_target_', title: ui_text(host.local_environment_name()), enabled: enabled}]
	targets << app.remote_servers.map(ui.ListItem{id: 'runtime_target_' + it.id, title: it.name, enabled: enabled})
	height := workbench_item_list_height(targets, 330)
	if list := workbench_item_list('workbench_list_runtime_targets', ui_text('目标主机'),
		ui.rect(6, 38, list_width - 12, height), targets, 'runtime_target_' + app.runtime_server_id) {
		selector << list
	}
	body := if app.show_runtime_downloads { runtime_downloads_view(app, width - x) } else if app.runtime_server_id == '' { runtime_local_view(app, width - x) } else { runtime_remote_view(app, width - x) }
	mut rows := []ui.Element{}
	body_top := if app.show_runtime_downloads { 84.0 } else { 106.0 }
	if app.show_runtime_downloads {
		rows << workbench_breadcrumb('runtime_catalog_breadcrumb', ui.rect(0, 26, width - 170, 34), [
				ui.BreadcrumbItem{id: 'runtimes', label: ui_text('运行包'), action_id: 'runtime_catalog_close'},
				ui.BreadcrumbItem{id: 'versions', label: ui_text('选择版本')},
		])
		rows << back_button('runtime_catalog_close', '返回运行包', width - 150, 26, 150, true)
	} else {
		rows << label('runtime_page_heading', '运行包', 0, 26, width - 120, 24, workbench_colors.ink)
		rows << label('runtime_page_help', '运行包提供 vhttpd 程序与依赖；运行环境保存配置、应用和数据。', 0, 62, width, 12, workbench_colors.muted)
		rows << back_button('runtime_close', '返回运行环境', width - 100, 26, 100, true)
	}
	rows << ui.view('runtime_selector', ui.rect(0, body_top, list_width, if height > 146 { height + 54 } else { 200.0 }), ui.BoxStyle{bg: workbench_colors.sidebar, radius: 8}, selector)
	rows << ui.view('runtime_detail', ui.rect(x, body_top, width - x, elements_height(body)), ui.BoxStyle{transparent: true}, body)
	return rows
}

fn elements_height(elements []ui.Element) f64 {
	mut height := 0.0
	for element in elements { if element.frame.y + element.frame.height > height { height = element.frame.y + element.frame.height } }
	return height + 24
}
