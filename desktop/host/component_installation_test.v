module host

import net
import app_meta
import app_bundle
import app_variables
import json2 as json
import net.http
import os
import time

fn installation_source(root string, id string) !(Project, int) {
	mut socket := net.listen_tcp(.ip, '127.0.0.1:0')!
	port := socket.addr()!.port()!
	socket.close()!
	dir := os.join_path(root, id)
	os.mkdir(dir)!
	os.write_file(dir + '/component.toml', '[listeners.${id}]\nprotocol="http"\nhost="127.0.0.1"\nport=${port}\n[engines.${id}]\nkind="vjsx"\nentry="main.mjs"\nruntime_profile="script"\nthread_count=1\n[adapters.${id}]\nkind="http-handler"\nengine="engine:${id}"\n[[pipelines]]\nid="${id}"\ningress="listener:${id}"\negress="adapter:${id}"\n')!
	os.write_file(dir + '/main.mjs', 'export default c => c.json({app:"${id}"},200)')!
	return project_from_file(dir + '/component.toml', dir)!, port
}

fn test_stopped_environment_installation_and_stale_preview() ! {
	root := os.join_path(os.real_path(os.temp_dir()), 'install-stopped-${os.getpid()}-${time.sys_mono_now()}')
	os.mkdir(root)!
	defer { os.rmdir_all(root) or {} }
	project := create_project(CreateProjectOptions{ name: 'environment', parent_dir: root, template: 'environment' })!
	mut manager := new_manager()
	manager.select_project(project)!
	source, _ := installation_source(root, 'alpha')!
	manager.preview_component(source, 'alpha')!
	main := os.read_file(project.config_path)!
	before_token := inspect_project(project)!.config_token
	os.write_file(source.workdir + '/main.mjs', 'export default c => c.json({app:"edited"},200)')!
	mut stale := false
	manager.install_component(manager.component_preview.id, '') or { stale = true }
	assert stale && os.read_file(project.config_path)! == main
	assert !os.exists(project.workdir + '/apps/alpha')
	manager.preview_component(source, 'alpha')!
	mut external := net.listen_tcp(.ip, '127.0.0.1:${inspect_project(project)!.admin_port}')!
	mut blocked := false
	manager.install_component(manager.component_preview.id, '') or { blocked = true }
	assert blocked && os.read_file(project.config_path)! == main
	external.close()!
	manager.install_component(manager.component_preview.id, '')!
	assert manager.phase == .stopped
	assert os.read_file(project.config_path)!.contains('apps/alpha/component.toml')
	assert os.read_file(project.workdir + '/apps/alpha/main.mjs')!.contains('edited')
	assert inspect_project(project)!.config_token == before_token
}

fn test_desktop_component_preview_builds_before_collecting_assets() ! {
	$if !windows {
		root := os.join_path(os.real_path(os.temp_dir()), 'frontend-preview-' + new_remote_id()!)
		os.mkdir(root)!
		defer { os.rmdir_all(root) or {} }
		project := create_project(CreateProjectOptions{ name: 'environment', parent_dir: root, template: 'environment' })!
		mut manager := new_manager()
		manager.select_project(project)!
		source, _ := installation_source(root, 'studio')!
		os.mkdir(os.join_path(source.workdir, 'web'))!
		builder := os.join_path(root, 'frontend-builder')
		os.write_file(builder, '#!/bin/sh\nprintf "%s" "$1" > ../frontend.mjs\n')!
		os.chmod(builder, 0o700)!
		old_path := os.getenv('PATH')
		os.setenv('PATH', root, true)
		defer { os.setenv('PATH', old_path, true) }

		manager.preview_component(source, 'studio')!
		assert !manager.component_preview.files.any(it.path.ends_with('/frontend.mjs'))
		os.write_file(os.join_path(source.workdir, frontend_build_config), json.encode(FrontendBuildConfig{
			command: ['frontend-builder', 'generated with spaces']
			cwd: 'web'
			outputs: ['frontend.mjs']
		}))!
		manager.preview_component(source, 'studio') or {
			assert err.msg().contains('frontend.mjs')
			assert manager.component_preview.id == ''
		}
		assert manager.component_preview.id == ''
		manager.preview_component_with_build(source, 'studio', '', [], true)!
		assert os.read_file(os.join_path(source.workdir, 'frontend.mjs'))! == 'generated with spaces'
		assert manager.component_preview.files.any(it.path.ends_with('/frontend.mjs'))
		assert !manager.component_preview.files.any(it.path.ends_with(frontend_build_config))

		os.write_file(builder, '#!/bin/sh\necho frontend-fixture-error >&2\nexit 1\n')!
		manager.preview_component(source, 'studio')!
		assert manager.component_preview.files.any(it.path.ends_with('/frontend.mjs'))
		manager.preview_component_with_build(source, 'studio', '', [], true) or {
			assert err.msg().contains('frontend-fixture-error')
			assert manager.component_preview.id == ''
			return
		}
		return error('failed build produced a deployment preview')
	}
}

fn test_real_empty_runtime_two_app_install_and_failed_warmup_rollback() ! {
	binary := os.getenv('VHTTPD_COMPONENT_TEST_BIN')
	if binary == '' { return }
	root := os.join_path(os.real_path(os.temp_dir()), 'install-live-${os.getpid()}-${time.sys_mono_now()}')
	os.mkdir(root)!
	defer { os.rmdir_all(root) or {} }
	project := create_project(CreateProjectOptions{ name: 'environment', parent_dir: root, template: 'environment' })!
	initial := os.read_file(project.config_path)!
	os.write_file(project.workdir + '/credentials.json', 'PRIVATE-FIXTURE')!
	mut manager := new_manager()
	defer { manager.shutdown() }
	manager.start_timeout = 20000
	manager.start(project, binary)!
	manager.installation_ready()!
	assert admin_ready(manager.info.admin_url, manager.token)
	assert manager.info.app_url == ''
	mut ports := []int{}
	for id in ['alpha', 'beta'] {
		source, port := installation_source(root, id)!
		ports << port
		if id == 'alpha' {
			meta := app_meta.initialize(source.workdir, id, 'component.toml')!
			os.write_file(source.workdir + '/app.json', json.encode(app_meta.Manifest{
				...meta
				variables: {'API_BASE_URL': app_meta.Variable{required: true}}
			}))!
			os.write_file(source.workdir + '/main.mjs', 'let baseUrl; export function app_startup(runtime) { baseUrl = runtime.getVar("API_BASE_URL"); if (!baseUrl) throw new Error("required variable"); } export default ctx => ctx.json({app:"alpha", baseUrl});')!
		}
		manager.preview_component(source, id)!
		if id == 'alpha' {
			assert manager.component_preview.missing_variables == ['API_BASE_URL']
			mut refused := false
			manager.install_component(manager.component_preview.id, binary) or { refused = true }
			assert refused && manager.phase == .running
			manager.install_component(manager.component_preview.id, binary, {'API_BASE_URL': 'https://alpha.example'})!
			assert http.get('http://127.0.0.1:${port}/')!.body.contains('https://alpha.example')
		} else {
			manager.install_component(manager.component_preview.id, binary)!
		}
		assert manager.phase == .running
		for i, active in ports {
			assert http.get('http://127.0.0.1:${active}/')!.body.contains(['alpha', 'beta'][i])
		}
		assert os.read_file(project.workdir + '/credentials.json')! == 'PRIVATE-FIXTURE'
		assert os.read_file(project.config_path)!.all_after('[server]') == initial.all_after('[server]')
	}
	before_failure := os.read_file(project.config_path)!
	broken, _ := installation_source(root, 'broken')!
	os.write_file(broken.workdir + '/main.mjs', 'throw new Error("fixture-warmup-failure"); export default c => c.json({ok:true},200);')!
	broken_meta := app_meta.initialize(broken.workdir, 'broken', 'component.toml')!
	os.write_file(broken.workdir + '/app.json', json.encode(app_meta.Manifest{
		...broken_meta
		variables: {'TOKEN': app_meta.Variable{required: true, secret: true}}
	}))!
	manager.preview_component(broken, 'broken')!
	installation := manager.component_preview.installation
	assert installation.id != ''
	mut rolled_back := false
	manager.install_component(manager.component_preview.id, binary, {'TOKEN': 'fixture-only'}) or { rolled_back = err.msg().contains('已恢复') }
	assert rolled_back, manager.message
	store := app_variables.for_application(project.config_path, app_bundle.ApplicationIdentity{
		app_id: installation.app_id, installation_id: installation.id
	})!
	assert store.lookup('TOKEN') == none
	assert manager.phase == .running
	assert os.read_file(project.config_path)! == before_failure
	assert !os.exists(project.workdir + '/apps/broken')
	for port in ports {
		assert http.get('http://127.0.0.1:${port}/')!.status_code == 200
	}
}

fn test_installation_uses_config_root_when_process_workdir_is_parent() ! {
 root := os.join_path(os.real_path(os.temp_dir()),'install-parent-${os.getpid()}-${time.sys_mono_now()}')
 os.mkdir(root)!
 defer {os.rmdir_all(root) or {}}
 environment := create_project(CreateProjectOptions{name:'server',parent_dir:root,template:'environment'})!
 project := project_from_file(environment.config_path,root)!
 source,_ := installation_source(root,'alpha')!
 mut manager := new_manager()
 manager.select_project(project)!
 manager.preview_component(source,'alpha')!
 manager.install_component(manager.component_preview.id,'')!
 assert os.exists(os.dir(project.config_path)+'/apps/alpha/main.mjs')
 assert !os.exists(root+'/apps/alpha/main.mjs')
 assert os.read_file(project.config_path)!.contains('apps/alpha/component.toml')
}

fn test_uninstall_cross_include_preserves_other_apps_data_and_credentials() ! {
 root := os.join_path(os.real_path(os.temp_dir()),'uninstall-${os.getpid()}-${time.sys_mono_now()}')
 os.mkdir(root)!
 defer {os.rmdir_all(root) or {}}
 project := create_project(CreateProjectOptions{name:'environment',parent_dir:root,template:'environment'})!
 mut manager := new_manager()
 manager.select_project(project)!
 token := inspect_project(project)!.config_token
 for name in ['alpha','beta'] {
  source,_ := installation_source(root,name)!
  // Both applications have nested includes, independently installed identities.
  os.write_file(source.workdir+'/routes.toml',os.read_file(source.config_path)!)!
  os.write_file(source.config_path,'include=["routes.toml"]\n')!
  app_meta.initialize(source.workdir,name,'component.toml')!
  manager.preview_component(source,name)!
  manager.install_component(manager.component_preview.id,'')!
 }
 identity := app_bundle.read_installation(project.workdir,'alpha')!
 before := os.read_file(project.config_path)!
 manager.uninstall_application('alpha','wrong-identity','') or {}
 assert os.read_file(project.config_path)! == before
 os.write_file(project.workdir+'/apps/alpha/data.json','PRESERVE USER DATA')!
 manager.uninstall_application('alpha',identity.id,'')!
 assert !os.read_file(project.config_path)!.contains('apps/alpha/component.toml')
 assert os.read_file(project.config_path)!.contains('apps/beta/component.toml')
 assert os.read_file(project.workdir+'/apps/alpha/data.json')! == 'PRESERVE USER DATA'
 assert os.is_file(project.workdir+'/apps/alpha/main.mjs')
 assert inspect_project(project)!.config_token == token
 assert configured_workspace(project.config_path).applications.map(it.id) == ['beta']
 assert os.ls(project.workdir+'/.desktop-uninstalls')!.len == 1
}

fn test_uninstall_refuses_shared_external_binding_and_keeps_every_include() ! {
 root := os.join_path(os.real_path(os.temp_dir()),'uninstall-bound-${os.getpid()}-${time.sys_mono_now()}')
 os.mkdir(root)!
 defer {os.rmdir_all(root) or {}}
 project := create_project(CreateProjectOptions{name:'environment',parent_dir:root,template:'environment'})!
 mut manager := new_manager()
 manager.select_project(project)!
 source,_ := installation_source(root,'alpha')!
 app_meta.initialize(source.workdir,'alpha','component.toml')!
 manager.preview_component(source,'alpha')!
 manager.install_component(manager.component_preview.id,'')!
 os.write_file(project.workdir+'/dependent.toml','[[pipelines]]\nid="dependent"\ningress="listener:alpha"\negress="adapter:alpha"\n')!
 original := os.read_file(project.config_path)!
 os.write_file(project.config_path, original.replace('include = [','include = ["dependent.toml", '))!
 before := os.read_file(project.config_path)!
 identity := app_bundle.read_installation(project.workdir,'alpha')!
 mut blocked := false
 manager.uninstall_application('alpha',identity.id,'') or {blocked = err.msg().contains('整项目校验')}
 assert blocked
 assert os.read_file(project.config_path)! == before
 assert os.is_file(project.workdir+'/apps/alpha/component.toml')
}

fn test_remove_environment_only_removes_registration_and_preserves_files() ! {
 root := os.join_path(os.real_path(os.temp_dir()),'remove-env-${os.getpid()}-${time.sys_mono_now()}')
 os.mkdir(root)!
 defer {os.rmdir_all(root) or {}}
 project := create_project(CreateProjectOptions{name:'environment',parent_dir:root,template:'environment'})!
 registry := root+'/projects.json'
 save_projects(registry,[project])!
 mut manager := new_manager()
 manager.select_project(project)!
 before := os.read_file(project.config_path)!
 manager.remove_environment(registry,project.config_path)!
 assert load_projects(registry,[])!.len == 0
 assert manager.project.config_path == ''
 assert os.read_file(project.config_path)! == before
 restored := project_from_file(project.config_path,project.workdir)!
 assert restored.config_path == project.config_path
}

fn test_real_uninstall_restart_failure_restores_whole_project() ! {
 $if windows {return}
 binary := os.getenv('VHTTPD_REMOVAL_TEST_BIN')
 if binary == '' {return}
 root := os.join_path(os.real_path(os.temp_dir()),'uninstall-retry-${os.getpid()}-${time.sys_mono_now()}')
 os.mkdir(root)!
 defer {os.rmdir_all(root) or {}}
 project := create_project(CreateProjectOptions{name:'environment',parent_dir:root,template:'environment'})!
 mut manager := new_manager()
 defer {manager.shutdown()}
 manager.select_project(project)!
 mut ports := []int{}
 for name in ['alpha','beta'] {
  source,port := installation_source(root,name)!
  ports << port
  app_meta.initialize(source.workdir,name,'component.toml')!
  manager.preview_component(source,name)!
  manager.install_component(manager.component_preview.id,'')!
 }
 identity := app_bundle.read_installation(project.workdir,'alpha')!
 before := os.read_file(project.config_path)!
 manager.start(project,binary)!
 manager.installation_ready()!
 // Deterministic injected candidate-only start failure. Restore must restart
 // the original complete project, rather than leaving half a configuration.
 wrapper := root+'/candidate-failure.sh'
 os.write_file(wrapper,'#!/bin/sh\nif ! grep -q apps/alpha/component.toml '+shell_quote(project.config_path)+'; then exit 1; fi\nexec '+shell_quote(binary)+' "$@"\n')!
 os.chmod(wrapper,0o700)!
 mut restored := false
 manager.uninstall_application('alpha',identity.id,wrapper) or {restored=err.msg().contains('已恢复')}
 assert restored
 assert os.read_file(project.config_path)! == before
 assert manager.phase == .running
 for port in ports {assert http.get('http://127.0.0.1:${port}/')!.status_code == 200}
 // Retry with the healthy executable: alpha disappears, beta stays live.
 manager.uninstall_application('alpha',identity.id,binary)!
 assert manager.phase == .running
 assert configured_workspace(project.config_path).applications.map(it.id) == ['beta']
 assert http.get('http://127.0.0.1:${ports[1]}/')!.status_code == 200
}
