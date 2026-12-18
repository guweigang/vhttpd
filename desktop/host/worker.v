module host

import time
import os

pub enum Action {
	attach_shared_relay
 takeover_auto_start
 database_relay_start
 database_relay_stop
 uninstall_application
 remove_environment
 remove_runtime
	preview_component
	install_component
	select_project
	start
	stop
	force_stop
	clear_logs
	show_all_logs
	open_admin
	open_config
	use_shared_relay
	use_relay_database
	takeover_start
	takeover_stop
	takeover_status
	takeover_prepare
	check_config
	preview_rollback
	compare_history
	restore_rollback
	shutdown
}

pub struct Command {
pub:
	build_frontend bool
	deployment_variables map[string]string
	attach_reply chan SharedRelayAttachResult = chan SharedRelayAttachResult{cap:1}
 default_relay &DefaultRelay = unsafe { nil }
 auto_takeover AutoTakeoverTarget
 registry string
	component_id string
 target_installation_id string
 adopt_engines []string
	component_source Project
	sequence u64
	action   Action
	project  Project
	rollback_id string
	version_id string
	before_id string
	config_source string
	binary   string
	shared_relay SharedRelay
	relay_database RelayDatabaseSelection
	database_resource_id string
	takeover TakeoverSelection
}

pub struct Worker {
pub:
 takeover_progress chan string = chan string{cap:1}
	ordinary_relay chan OrdinaryLocalRequest = chan OrdinaryLocalRequest{cap: 4}
	mcp_takeover chan McpTakeoverRequest = chan McpTakeoverRequest{cap: 4}
	development chan DevelopmentCall = chan DevelopmentCall{cap: 8}
	commands  chan Command  = chan Command{cap: 8}
	snapshots chan Snapshot = chan Snapshot{cap: 1}
	done      chan bool     = chan bool{cap: 1}
}

pub fn new_worker() Worker {
	w := Worker{}
	spawn supervise(w)
	return w
}

fn local_processes(managers map[string]&Manager) map[string]Phase {
	mut processes := map[string]Phase{}
	for path, manager in managers {
		if !isnil(manager.process) { processes[path] = manager.phase }
	}
	return processes
}

fn shutdown_local_manager(mut manager Manager) {
	manager.shutdown()
	manager.close_managed_database(false) or { eprintln(err.msg()) }
}

struct ScopedDevelopment {
	access &DevelopmentAccess
	grant &DevelopmentAccess = unsafe { nil }
mut:
	state DevelopmentState
	manager &Manager = unsafe { nil }
}

fn scoped_manager(mut managers map[string]&Manager, project Project) !&Manager {
	if project.config_path == '' { return error('environment_id_required') }
	mut selected := managers[project.config_path] or { new_persistent_manager() }
	if selected.project != project {
		if !isnil(selected.process) { return error('environment_changed_while_running') }
		selected.select_project(project)!
	}
	managers[project.config_path] = selected
	return selected
}

fn supervise(w Worker) {
	mut manager := new_persistent_manager()
	mut managers := map[string]&Manager{}
	mut development := DevelopmentState{}
	mut scopes := map[u64]&ScopedDevelopment{}
	mut notice := ''
	mut sequence := u64(0)
	mut component_result := OperationResult{}
	for {
		select {
			req := <-w.ordinary_relay {
				mut selected := if isnil(req.owner.access.parent) { manager } else {
					scoped_manager(mut managers, req.owner.access.selection().project) or {
						req.reply <- OrdinaryLocalReply{error: true}
						continue
					}
				}
				value := selected.ordinary_local(req) or { req.reply <- OrdinaryLocalReply{error: true}; continue }
				req.reply <- value
			}
			req := <-w.mcp_takeover {
				mut selected := if isnil(req.access.parent) { manager } else {
					scoped_manager(mut managers, req.access.selection().project) or {
						req.reply <- DevelopmentReply{error: true, value: err.msg()}
						continue
					}
				}
				value := selected.mcp_takeover(req) or {
					req.reply <- DevelopmentReply{error: true, value: err.msg()}
					continue
				}
				req.reply <- DevelopmentReply{value: value}
			}
			call := <-w.development {
				if call.tool == '_runtime_package_select' && local_processes(managers).len > 0 {
					call.reply <- DevelopmentReply{error: true, value: 'stop_local_runtime_before_package_selection'}
					continue
				}
				if !isnil(call.access.parent) {
					for key, scope in scopes {
						if scope.access.is_revoked() || (!isnil(scope.grant) && scope.grant.is_revoked()) {
							if !isnil(scope.manager) && !isnil(scope.manager.process) { continue }
							if !isnil(scope.manager) { managers.delete(scope.manager.project.config_path) }
							scopes.delete(key)
						}
					}
					if call.access.is_revoked() {
						call.reply <- DevelopmentReply{error: true, value: 'MCP service disabled'}
						continue
					}
					key := u64(if isnil(call.grant) { uint(call.access) } else { uint(call.grant) })
					mut scope := scopes[key] or { &ScopedDevelopment{ access: call.access, grant: call.grant } }
					scopes[key] = scope
					project := call.access.selection().project
					source := project.source_workspace || call.access.selection().source_workspace
					mut selected := if source && !isnil(call.grant) {
						scoped_manager(mut managers, project) or {
							call.reply <- DevelopmentReply{error: true, value: err.msg()}
							continue
						}
					} else if source {
						if isnil(scope.manager) { scope.manager = new_persistent_manager() }
						scope.manager
					} else if project.config_path == '' {
						// Global guidance and templates have no runtime owner.
						new_persistent_manager()
					} else {
						scoped_manager(mut managers, project) or {
							call.reply <- DevelopmentReply{error: true, value: err.msg()}
							continue
						}
					}
					previous := selected.project.config_path
					// Source binding can change the configuration path. Reserve it
					// against the other managers before writing a template.
					if source {
						scope.state.source_manager_paths = managers.keys().filter(it != previous)
					}
					result := if call.tool == '_takeover_snapshot' {
						DevelopmentReply{value: json_encode_takeover_snapshot(selected.snapshot())}
					} else {
						scope.state.execute(mut selected, call)
					}
					if source {
						current := selected.project.config_path
						if previous != current && previous != '' { managers.delete(previous) }
						if current != '' { managers[current] = selected }
					}
					call.reply <- result
					continue
				}
				previous := manager.project.config_path
				result := development.execute(mut manager, call)
				current := manager.project.config_path
				if previous != current {
					managers.delete(previous)
					if current != '' {
						if existing := managers[current] {
							manager = existing
						} else {
							managers[current] = manager
						}
					}
				}
				call.reply <- result
			}
			command := <-w.commands {
				sequence = command.sequence
				match command.action {
					.attach_shared_relay {
						notice = ''
						added := manager.attach_shared_relay(command.project, command.shared_relay) or {
							command.attach_reply <- SharedRelayAttachResult{error:err.msg()}
							continue
						}
						command.attach_reply <- SharedRelayAttachResult{added:added}
					}
                    .takeover_auto_start {
                        notice = ''
                        manager.auto_takeover_start(command,w.takeover_progress) or {notice=err.msg()}
                    }
                    .database_relay_start {
                        notice = ''
                        manager.database_relay_start(command,w.takeover_progress) or {notice=err.msg()}
                    }
                    .database_relay_stop {
                        notice = ''
                        if manager.database_relay.id == '' {
                            notice = '当前环境没有 Workbench 创建的数据库 Relay。'
                        } else if manager.database_relay.target.binding.application_identity_mismatch(command.takeover) {
                            notice = '此数据库 Relay 属于其他应用安装。'
                        } else if manager.database_relay.with_takeover && !isnil(manager.process) && manager.takeover_selection.relay_id != '' {
                            manager.stop_takeover_and_database(manager.takeover_selection) or {notice=err.msg()}
                        } else {
                            manager.close_managed_database(!isnil(manager.process)) or {notice=err.msg()}
                        }
                    }
                    .uninstall_application, .remove_environment, .remove_runtime {
                        notice = ''
                        target := manager.project.config_path
                        match command.action {
                         .uninstall_application {manager.uninstall_application(command.component_id, command.target_installation_id, command.binary) or {notice=err.msg()}}
                         .remove_environment {
                             manager.remove_environment(command.registry, command.project.config_path) or {notice=err.msg()}
                             if manager.project.config_path == '' { managers.delete(target) }
                         }
                         .remove_runtime {
                             if local_processes(managers).len > 0 {
                                 notice = '请先停止本机运行环境，再整理运行包。'
                             } else {
                                 manager.remove_runtime(command.version_id, os.executable(), '') or {notice=err.msg()}
                             }
                         }
                         else {}
                        }
                        component_result = OperationResult{sequence:command.sequence,action:command.action.str(),target:target,error:notice != '',message:if notice != '' {notice} else {manager.message}}
                    }

                    .preview_component, .install_component {
                        notice = ''
                        if command.action == .preview_component {
							manager.preview_component_with_build(command.component_source,
								command.component_id, command.target_installation_id, command.adopt_engines,
								command.build_frontend) or { notice = application_identity_hint(err.msg()) }
                        } else {
                            manager.install_component(command.version_id, command.binary, command.deployment_variables) or { notice = err.msg() }
                        }
                        component_result = OperationResult{sequence:command.sequence, action:if command.action == .preview_component {'preview'} else {'install'}, target:manager.project.config_path, preview_id:manager.component_preview.id, error:notice != '', message:if notice != '' {notice} else {manager.message}}
                    }
					.select_project {
						notice = ''
						component_result = OperationResult{}
						path := command.project.config_path
						manager = managers[path] or { new_persistent_manager() }
						if manager.project != command.project && isnil(manager.process) {
							manager.select_project(command.project) or { notice = err.msg() }
						}
						if path != '' { managers[path] = manager }
					}
					.start {
						notice = ''
						path := command.project.config_path
						if manager.project.config_path != path {
							manager = managers[path] or { new_persistent_manager() }
						}
						manager.start(command.project, command.binary) or { notice = err.msg() }
						if path != '' { managers[path] = manager }
					}
					.open_config {
						notice = ''
						manager.open_config(command.config_source) or { notice = err.msg() }
					}
					.use_shared_relay {
						notice = ''
						manager.use_shared_relay(command.shared_relay) or { notice = err.msg() }
					}
					.use_relay_database {
						notice = ''
						manager.use_relay_database(command.shared_relay, command.relay_database) or { notice = err.msg() }
					}
                    .takeover_start, .takeover_stop, .takeover_status {
                        notice = ''
                        action := if command.action == .takeover_start {'start'} else if command.action == .takeover_stop {'stop'} else {'status'}
                        if action == 'stop' {
                            manager.stop_takeover_and_database(command.takeover) or {notice=err.msg()}
                        } else {
                            manager.control_takeover(action,command.takeover) or {notice=err.msg()}
                        }
                    }
                    .takeover_prepare {
                        notice = ''
                        manager.prepare_takeover_receiver(command.takeover) or {notice=err.msg()}
                    }
					.preview_rollback {
						notice = ''
						if command.version_id == '' { manager.preview_config_rollback() or { notice = err.msg() } } else { manager.preview_history_rollback(command.version_id) or { notice = err.msg() } }
					}
					.compare_history {
						notice = ''
						manager.compare_history_versions(command.before_id, command.version_id) or { notice = err.msg() }
					}
					.restore_rollback {
						notice = ''
						manager.restore_config_rollback(command.rollback_id) or { notice = err.msg() }
					}
					.check_config { manager.refresh_config_status() }
					.stop { notice = ''; manager.stop() }
					.force_stop { notice = ''; manager.force_stop() }
					.clear_logs { manager.clear_logs() }
					.show_all_logs { manager.log_filter = '' }
					.open_admin {
						notice = ''
						if manager.snapshot().phase == .running {
							manager.open_admin() or { notice = err.msg() }
						}
					}
					.shutdown {
						mut pending := []thread{}
						for path, mut background in managers {
							if path != manager.project.config_path {
								pending << spawn shutdown_local_manager(mut background)
							}
						}
						shutdown_local_manager(mut manager)
						pending.wait()
						w.done <- true
						return
					}
				}
			}
			else {
			}
		}
		manager.tick()
		manager.poll_managed_database()
		for path, mut background in managers {
			if path != manager.project.config_path {
				if !isnil(background.process) { background.tick() }
				background.poll_managed_database()
			}
		}
		s := manager.snapshot()
		message := if notice != '' { notice } else { s.message }
		snapshot := Snapshot{ ...s, sequence: sequence, message: message, component_result:component_result, local_processes: local_processes(managers) }
		select {
			w.snapshots <- snapshot {
			}
			else {
			}
		}
		time.sleep(70 * time.millisecond)
	}
}
