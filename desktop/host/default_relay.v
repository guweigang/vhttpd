module host

import config
import crypto.rand
import crypto.subtle
import json2 as json
import net
import net.http
import os
import sync
import time

const desktop_takeover_control_route = 'desktop/debug-control'

pub const default_relay_name = '本机 Relay'

pub struct DefaultRelayBinding {
pub:
	target_id string
	connection_id string
}

pub fn load_default_relay_binding() !DefaultRelayBinding {
	path := os.join_path(workbench_data_dir(), 'default-relay.json')
	if !os.exists(path) { return DefaultRelayBinding{} }
	if os.is_link(path) || os.file_size(path) > 4096 { return error('invalid_default_relay_binding') }
	return json.decode[DefaultRelayBinding](os.read_file(path)!)!
}

pub fn save_default_relay_binding(binding DefaultRelayBinding) ! {
	root := workbench_data_dir()
	os.mkdir_all(root, mode: 0o700)!
	path := os.join_path(root, 'default-relay.json')
	temp := path + '.' + new_remote_id()!
	defer { os.rm(temp) or {} }
	fd := create_project_file(temp)!
	write_project_contents(fd, json.encode(binding))!
	replace_recovery_data(temp, path)!
}

@[heap]
pub struct DefaultRelay {
pub:
	binding DefaultRelayBinding
	connection SharedRelay
	token string
mut:
	mu &sync.Mutex = sync.new_mutex()
	server &http.Server = unsafe { nil }
	process &os.Process = unsafe { nil }
	directory string
	admin string
	mcp string
	in_flight int
	receiver RelayReceiver
}

struct RelayReceiver {
	admin string
	token string
	selection TakeoverSelection
	expires_ms i64
}

struct RelayTakeoverEnvelope {
	application_id string
	installation_id string
	local_engine_id string
	app_id string
	account string
	method string
	path string
}

struct DefaultRelayGateway {
	owner &DefaultRelay
}

pub fn start_default_relay(binding DefaultRelayBinding, connection SharedRelay, binary string) !&DefaultRelay {
	if binding.target_id == '' || binding.connection_id != connection.id || !connection.is_native()
		|| connection.token == '' || !connection.url.starts_with('wss://') {
		return error('default_relay_requires_authenticated_wss_hub')
	}
	agent := shared_relay_agent_toml(connection, connection.relay_id, 'desktop-default-' + new_remote_id()!, true)!
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	address := listener.addr()!.str()
	mut reservation := net.listen_tcp(.ip, '127.0.0.1:0')!
	admin := reservation.addr()!.str()
	port := reservation.addr()!.port()!
	token := rand.bytes(32)!.hex()
	dir := os.join_path(os.real_path(os.temp_dir()), 'vhttpd-desktop-relay-' + new_remote_id()!)
	os.mkdir(dir, mode: 0o700)!
	mut relay := &DefaultRelay{ binding: binding, connection: connection, token: token, directory: dir, admin: 'http://' + admin }
	mut success := false
	defer {
		reservation.close() or {}
		if !success {
			if isnil(relay.server) { listener.close() or {} }
			relay.close()
		}
	}
	path := os.join_path(dir, 'relay.toml')
	os.write_file(path, 'version = 2
[server]
pid_file = "relay.pid"
[listeners.admin]
protocol = "http"
transport = "tcp"
host = "127.0.0.1"
port = ${port}
[control]
listener = "listener:admin"
token = "${token}"
' + agent + '
[adapters.desktop-mcp]
kind = "mcp-upstream"
options.url = "http://${address}/${token}/mcp"
[[pipelines]]
id = "relay/local-mcp"
ingress = "relay:${connection.relay_id}"
egress = "adapter:desktop-mcp"
[adapters.desktop-takeover]
kind = "mcp-upstream"
options.url = "http://${address}/${token}/takeover"
int_options.timeout_ms = 58000
[[pipelines]]
id = "debug/http"
ingress = "relay:${connection.relay_id}"
egress = "adapter:desktop-takeover"
')!
	config.load_runtime_plan_file(path)!
	mut server := &http.Server{ addr: address, listener: listener, handler: DefaultRelayGateway{ owner: relay }, show_startup_message: false, worker_num: 4, write_timeout: 120 * time.second }
	relay.server = server
	spawn server.listen_and_serve()
	server.wait_till_running()!
	reservation.close()!
	mut process := os.new_process(os.real_path(binary))
	process.set_work_folder(dir)
	process.set_args(['--config', path])
	$if windows { process.create_no_window = true }
	process.run()
	relay.process = process
	if !process.is_alive() { return error('default_relay_agent_start_failed') }
	success = true
	return relay
}

pub fn (mut r DefaultRelay) close() {
	if !isnil(r.process) {
		r.process.signal_kill()
		r.process.wait()
		r.process.close()
		r.process = unsafe { nil }
	}
	if !isnil(r.server) {
		r.server.close()
		r.server = unsafe { nil }
	}
	if r.directory != '' {
		os.rmdir_all(r.directory) or {}
		r.directory = ''
	}
}

pub fn (mut r DefaultRelay) set_mcp(url string) {
	r.mu.@lock()
	defer { r.mu.unlock() }
	r.mcp = url
}

pub fn (r &DefaultRelay) state() string {
	if !r.alive() { return 'stopped' }
	response := r.admin_request(.get, '/admin/runtime/relay', '') or { return 'starting' }
	if response.status_code != 200 { return 'starting' }
	data := json.decode[RelayLiveData](response.body) or { return 'starting' }
	for agent in data.agents {
		if agent.relay_id == r.connection.relay_id { return agent.state }
	}
	return 'connecting'
}

fn (r &DefaultRelay) admin_request(method http.Method, path string, body string) !http.Response {
	mut header := http.new_header(key: .content_type, value: 'application/json')
	header.add_custom('x-vhttpd-admin-token', r.token)!
	return http.fetch(http.FetchConfig{ url: r.admin + path, method: method, header: header, data: body,
		read_timeout: if method == .get { 300 * time.millisecond } else { 12 * time.second },
		allow_redirect: false, max_retries: 1, disable_connection_reuse: true })
}

fn (mut r DefaultRelay) set_receiver(receiver RelayReceiver) ! {
	r.mu.@lock()
	defer { r.mu.unlock() }
	if r.receiver.admin != '' && (r.receiver.admin != receiver.admin || r.receiver.selection != receiver.selection) && r.receiver.expires_ms > time.now().unix_milli() && receiver.admin != '' {
		return error('default_relay_already_has_takeover_receiver')
	}
	if receiver.admin != '' && r.in_flight > 0 && r.receiver.selection != receiver.selection {
		return error('default_relay_takeover_draining')
	}
	r.receiver = receiver
}

pub fn (r &DefaultRelay) alive() bool {
	return !isnil(r.process) && r.process.is_alive()
}

fn (mut gateway DefaultRelayGateway) handle(request http.Request) http.Response {
	r := gateway.owner
	path := request.url.all_before('?')
	key := path.trim_string_left('/').all_before('/')
	if subtle.constant_time_compare(key.bytes(), r.token.bytes()) != 1 {
		return http.Response{ status_code: 404 }
	}
	r.mu.@lock()
	mcp := r.mcp
	receiver := r.receiver
	r.mu.unlock()
	mut target := ''
	mut headers := request.header
	headers.delete(.host)
	headers.delete(.content_length)
	match path.all_after('/' + key + '/') {
		'mcp' {
			if mcp == '' { return http.Response{ status_code: 401, body: 'MCP grant inactive' } }
			target = mcp
		}
		'takeover' {
			if request.method != .post || request.data.len > 2097152 || receiver.admin == '' || receiver.expires_ms <= time.now().unix_milli() {
				return http.Response{ status_code: 403 }
			}
			input := json.decode[RelayTakeoverEnvelope](request.data) or { return http.Response{ status_code: 400 } }
			s := receiver.selection
			if input.method != 'POST' || input.application_id != s.application_id || input.installation_id != s.installation_id
				|| input.local_engine_id != s.local_engine_id || input.app_id != s.open_app_id || input.account !in s.accounts {
				return http.Response{ status_code: 403 }
			}
			mut owner := gateway.owner
			owner.mu.@lock()
			if owner.receiver != receiver {
				owner.mu.unlock()
				return http.Response{ status_code: 403 }
			}
			owner.in_flight++
			owner.mu.unlock()
			response := forward_default_takeover(receiver, request)
			owner.mu.@lock()
			owner.in_flight--
			owner.mu.unlock()
			return response
		}
		else { return http.Response{ status_code: 404 } }
	}
	return default_relay_forward(target, request, headers)
}

fn forward_default_takeover(receiver RelayReceiver, request http.Request) http.Response {
	target := receiver.admin + '/admin/runtime/takeover/execute'
	mut headers := http.new_header(key: .content_type, value: 'application/json')
	headers.add_custom('x-vhttpd-admin-token', receiver.token) or { return http.Response{ status_code: 500 } }
	return default_relay_forward(target, request, headers)
}

fn default_relay_forward(target string, request http.Request, headers http.Header) http.Response {
	return http.fetch(http.FetchConfig{ url: target, method: request.method, header: headers,
		data: request.data, read_timeout: 55 * time.second, allow_redirect: false, max_retries: 1,
		disable_connection_reuse: true }) or {
		http.Response{ status_code: 502, body: 'local_relay_upstream_unavailable' }
	}
}
