module host

import crypto.rand
import crypto.sha1
import crypto.sha256
import encoding.base64
import json2 as json
import net
import net.ssl
import net.urllib
import os
import relay
import sync
import time

pub struct RelayTargetPrincipal {
pub:
	id    string
	email string
	name  string
}

pub struct RelayTargetLimits {
pub:
	max_bundle_bytes int = 16 * 1024 * 1024
	max_bundle_files int = 512
}

pub struct RelayTargetCapabilities {
pub:
	protocol_version int
	mode             string
	deploy_kind      string
	provider_name    string
	principal        RelayTargetPrincipal
	capabilities     []string
	limits           RelayTargetLimits
}

pub struct RelayManagedEnvironment {
pub:
	env_id               string
	project_id           string
	project_name         string
	env_name             string
	wx_app_id            string
	wx_secret_configured bool
	active_release_id    string
	public_base_url      string
	status               string
	created_at           i64
	updated_at           i64
}

pub struct RelayDeployFile {
pub:
	path        string
	action      string
	size        int
	sha256      string
	data_base64 string
}

pub struct RelayDeployPreview {
pub:
	deployment_id   string
	env_id          string
	artifact_sha256 string
	functions       []string
	functions_root  string
	files           []RelayDeployFile
	total_bytes     int
	warnings        []string
	preserved       []string
}

pub struct RelayDeployResult {
pub:
	deployment_id     string
	env_id            string
	release_id        string
	active_release_id string
	artifact_sha256   string
	functions         []string
	status            string
	created_at        i64
	updated_at        i64
}

pub struct RelayRelease {
pub:
	release_id      string
	artifact_sha256 string
	functions       []string
	note            string
	status          string
	active          bool
	deployed_by     string
	created_at      i64
}

pub struct RelayEnvVar {
pub:
	key           string
	value_preview string
	is_secret     bool
	configured    bool
	system        bool
	updated_at    i64
}

pub struct RelayEnvVarInput {
pub:
	key       string
	value     string
	is_secret bool
}

pub struct RelayFunctionLog {
pub:
	log_id        string
	env_id        string
	function_name string
	request_id    string
	open_id       string
	status        int
	duration_ms   int
	error_code    string
	message       string
	created_at    i64
}

pub struct RelayTargetResponse {
pub:
	status  int
	body    string
	headers map[string]string
}

struct RelayEnvsListResponse {
	environments []RelayManagedEnvironment
}

struct RelayReleasesListResponse {
	releases []RelayRelease
}

struct RelayVarsListResponse {
	variables []RelayEnvVar
}

struct RelayLogsQueryResponse {
	logs []RelayFunctionLog
}

struct RelayDeployPreparePayload {
	env_id             string
	source_fingerprint string
	files              []RelayDeployFile
}

struct RelayDeployCommitPayload {
	env_id        string
	deployment_id string
	note          string
}

struct RelayRollbackPayload {
	env_id     string
	release_id string
}

struct RelayEnvIdPayload {
	env_id string
	limit  int
}

struct RelayVarsUpsertPayload {
	env_id string
	set    []RelayEnvVarInput
	remove []string
}

struct RelayLogsQueryPayload {
	env_id        string
	function_name string
	limit         int
}

struct RelayTakeoverControlPayload {
	action   string
	app_id   string
	accounts []string
	lease_id string
	ttl_ms   int = 900000
}

@[heap]
pub struct RelayTargetClient {
pub:
	url          string
	relay_id     string
	node_id      string
	principal_id string
mut:
	mu     sync.Mutex
	tcp    &net.TcpConn = unsafe { nil }
	tls    &ssl.SSLConn = unsafe { nil }
	secure bool
	closed bool
}

pub fn validate_relay_target_url(raw string) ! {
	trimmed := raw.trim_space()
	if trimmed == '' {
		return error('请填写 Relay 地址。')
	}
	u := urllib.parse(trimmed) or { return error('Relay 地址格式无效。') }
	if u.scheme == 'wss' {
		if u.hostname().trim_space() == '' {
			return error('Relay 地址缺少主机名。')
		}
		return
	}
	if u.scheme == 'ws' && u.hostname() in ['127.0.0.1', 'localhost'] {
		return
	}
	return error('Relay 地址必须使用 wss://（本机调试可使用 ws://127.0.0.1:...）。')
}

pub fn connect_relay_target(raw_url string, raw_relay_id string, raw_token string) !&RelayTargetClient {
	validate_relay_target_url(raw_url)!
	relay_id := if raw_relay_id.trim_space() != '' { raw_relay_id.trim_space() } else { 'workbench' }
	token := raw_token.trim_space()
	if token == '' {
		return error('请填写 Relay Access Token。')
	}
	u := urllib.parse(raw_url.trim_space())!
	secure := u.scheme == 'wss'
	port := if u.port() != '' {
		u.port()
	} else if secure {
		'443'
	} else {
		'80'
	}
	authority_host := if u.hostname().contains(':') { '[${u.hostname()}]' } else { u.hostname() }
	mut tcp := net.dial_tcp('${authority_host}:${port}') or {
		return error('无法连接到 Relay 地址，请检查网络、域名与端口。')
	}
	tcp.set_write_timeout(10 * time.second)
	tcp.set_read_timeout(10 * time.second)
	mut tls := &ssl.SSLConn(unsafe { nil })
	if secure {
		ca := if os.is_file('/etc/ssl/cert.pem') { '/etc/ssl/cert.pem' } else { '' }
		tls = ssl.new_ssl_conn(validate: true, verify: ca) or {
			tcp.close() or {}
			return error('TLS 初始化失败。')
		}
		tls.connect(mut tcp, u.hostname()) or {
			tls.shutdown() or {}
			tcp.close() or {}
			return error('TLS 握手失败，请检查证书与域名。')
		}
	}
	node_id := 'workbench-relay-' + (rand.bytes(8) or { [u8(1), 2, 3, 4] }).hex()
	mut client := &RelayTargetClient{
		url:      raw_url.trim_space()
		relay_id: relay_id
		node_id:  node_id
		tcp:      tcp
		tls:      tls
		secure:   secure
	}
	mut ok := false
	defer {
		if !ok {
			client.close()
		}
	}
	key := base64.encode(rand.bytes(16)!)
	path := (if u.escaped_path() == '' { '/' } else { u.escaped_path() }) + if u.raw_query != '' { '?' + u.raw_query } else { '' }
	req := 'GET ${path} HTTP/1.1\r\nHost: ${authority_host}:${port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: ${key}\r\nSec-WebSocket-Version: 13\r\nAuthorization: Bearer ${token}\r\n\r\n'
	client.write_raw(req.bytes())!
	mut header := []u8{}
	deadline := time.ticks() + 10000
	for header.len < 16384 {
		header << client.read_exact(1, deadline)!
		if header.len >= 4 && header[header.len - 4..].bytestr() == '\r\n\r\n' {
			break
		}
	}
	lines := header.bytestr().split('\r\n')
	if lines.len < 2 || !lines[0].starts_with('HTTP/1.1 101 ') {
		return error('WebSocket 升级失败，请检查 Relay 路径。')
	}
	mut headers := map[string]string{}
	for line in lines[1..] {
		if line.contains(':') {
			headers[line.all_before(':').to_lower()] = line.all_after(':').trim_space()
		}
	}
	expected := base64.encode(sha1.sum((key + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').bytes()))
	if headers['sec-websocket-accept'] != expected {
		return error('WebSocket 握手校验失败。')
	}

	// Send authenticated hello frame and await hello_ack.
	hello := relay.registration_hello_frame(relay.RegistrationRequest{
		node_id:      node_id
		relay_id:     relay_id
		mode:         .agent
		carrier:      'websocket'
		token:        token
		trace_id:     node_id
		max_channels: 16
	})!
	client.send_ws_frame(1, relay.encode_frame(hello)!.bytes())!
	ack := client.read_relay_frame(10000)!
	if ack.kind != .hello_ack {
		err_msg := if ack.body != '' { ack.body } else { ack.metadata['error'] or { 'unauthorized' } }
		return error('Relay 鉴权失败：${err_msg}')
	}
	principal_id := ack.metadata['principal_id'] or { '' }
	ok = true
	return &RelayTargetClient{
		url:          client.url
		relay_id:     client.relay_id
		node_id:      client.node_id
		principal_id: principal_id
		tcp:          client.tcp
		tls:          client.tls
		secure:       client.secure
	}
}

pub fn (mut c RelayTargetClient) close() {
	c.mu.@lock()
	defer { c.mu.unlock() }
	if c.closed {
		return
	}
	c.closed = true
	c.send_ws_frame_unlocked(8, [u8(3), 232]) or {}
	if c.secure && !isnil(c.tls) {
		c.tls.shutdown() or {}
		c.tls = unsafe { nil }
	}
	if !isnil(c.tcp) {
		c.tcp.close() or {}
		c.tcp = unsafe { nil }
	}
}

pub fn (mut c RelayTargetClient) is_connected() bool {
	c.mu.@lock()
	defer { c.mu.unlock() }
	return !c.closed && !isnil(c.tcp)
}

fn (mut c RelayTargetClient) write_raw(data []u8) ! {
	if c.closed || isnil(c.tcp) {
		return error('relay_target_closed')
	}
	mut offset := 0
	for offset < data.len {
		n := if c.secure { c.tls.write(data[offset..])! } else { c.tcp.write(data[offset..])! }
		if n <= 0 {
			return error('relay_write_failed')
		}
		offset += n
	}
}

fn (mut c RelayTargetClient) read_exact(size int, deadline i64) ![]u8 {
	if c.closed || isnil(c.tcp) {
		return error('relay_target_closed')
	}
	mut data := []u8{len: size}
	mut pos := 0
	for pos < size {
		remaining := deadline - time.ticks()
		if remaining <= 0 {
			return error('relay_timeout')
		}
		c.tcp.set_read_timeout(remaining * time.millisecond)
		if c.secure {
			c.tls.set_read_timeout(remaining * time.millisecond)
		}
		mut chunk := []u8{len: size - pos}
		n := if c.secure { c.tls.read(mut chunk)! } else { c.tcp.read(mut chunk)! }
		if n <= 0 {
			return error('relay_connection_closed')
		}
		copy(mut data[pos..], chunk[..n])
		pos += n
	}
	return data
}

fn (mut c RelayTargetClient) send_ws_frame(op u8, payload []u8) ! {
	c.mu.@lock()
	defer { c.mu.unlock() }
	c.send_ws_frame_unlocked(op, payload)!
}

fn (mut c RelayTargetClient) send_ws_frame_unlocked(op u8, payload []u8) ! {
	if payload.len > 32 * 1024 * 1024 {
		return error('relay_frame_too_large')
	}
	mask := rand.bytes(4)!
	mut out := []u8{cap: payload.len + 14}
	out << (u8(0x80) | op)
	if payload.len < 126 {
		out << (u8(payload.len) | 0x80)
	} else if payload.len <= 65535 {
		out << u8(126 | 0x80)
		out << u8((payload.len >> 8) & 0xff)
		out << u8(payload.len & 0xff)
	} else {
		out << u8(127 | 0x80)
		n := u64(payload.len)
		for shift in [56, 48, 40, 32, 24, 16, 8, 0] {
			out << u8((n >> shift) & 0xff)
		}
	}
	out << mask
	for i, b in payload {
		out << (b ^ mask[i % 4])
	}
	c.write_raw(out)!
}

fn (mut c RelayTargetClient) read_relay_frame(timeout_ms i64) !relay.WireFrame {
	deadline := time.ticks() + timeout_ms
	for _ in 0 .. 32 {
		h := c.read_exact(2, deadline)!
		if h[0] & 0x70 != 0 {
			return error('relay_invalid_ws_header')
		}
		masked := (h[1] & 0x80) != 0
		mut length := u64(h[1] & 0x7f)
		if length == 126 {
			ext := c.read_exact(2, deadline)!
			length = (u64(ext[0]) << 8) | u64(ext[1])
		} else if length == 127 {
			ext := c.read_exact(8, deadline)!
			length = 0
			for b in ext {
				length = (length << 8) | u64(b)
			}
		}
		if length > 32 * 1024 * 1024 {
			return error('relay_frame_too_large')
		}
		mut mask_key := []u8{}
		if masked {
			mask_key = c.read_exact(4, deadline)!
		}
		mut body := if length > 0 { c.read_exact(int(length), deadline)! } else { []u8{} }
		if masked {
			for i in 0 .. body.len {
				body[i] ^= mask_key[i % 4]
			}
		}
		op := h[0] & 0x0f
		if op == 9 {
			c.send_ws_frame_unlocked(10, body)!
			continue
		}
		if op == 10 {
			continue
		}
		if op == 8 {
			return error('relay_connection_closed')
		}
		if op != 1 && op != 2 {
			continue
		}
		return relay.decode_frame(body.bytestr())!
	}
	return error('relay_timeout')
}

pub fn (mut c RelayTargetClient) call(route string, body string, timeout_ms i64) !RelayTargetResponse {
	c.mu.@lock()
	defer { c.mu.unlock() }
	if c.closed || isnil(c.tcp) {
		return error('Relay 连接已断开，请重新连接。')
	}
	req_id := 'rpc-' + (rand.bytes(10) or { [u8(1), 2, 3, 4] }).hex()
	frame := relay.WireFrame{
		version:    relay.wire_version
		kind:       .open
		id:         req_id
		request_id: req_id
		trace_id:   req_id
		channel_id: req_id
		route:      route
		metadata:   {
			'relay_id': c.relay_id
			'node_id':  c.node_id
		}
		headers:    {
			'content-type': 'application/json'
		}
		body:       body
	}
	c.send_ws_frame_unlocked(1, relay.encode_frame(frame)!.bytes())!
	deadline := time.ticks() + timeout_ms
	for {
		remaining := deadline - time.ticks()
		if remaining <= 0 {
			return error('远端 Relay 请求超时。')
		}
		reply := c.read_relay_frame(remaining)!
		if relay.frame_is_pipeline_response(reply) && relay.frame_response_target_id(reply) == req_id {
			status := (reply.metadata['status'] or { '200' }).int()
			return RelayTargetResponse{
				status:  if status > 0 { status } else { 200 }
				body:    reply.body
				headers: reply.headers.clone()
			}
		}
	}
	return error('远端未返回响应。')
}

pub fn (mut c RelayTargetClient) fetch_capabilities() !RelayTargetCapabilities {
	res := c.call('workbench/remote/capabilities', '{}', 10000)!
	if res.status != 200 {
		return error('读取远端能力失败（HTTP ${res.status}）。')
	}
	return json.decode[RelayTargetCapabilities](res.body)!
}

pub fn (mut c RelayTargetClient) list_environments() ![]RelayManagedEnvironment {
	res := c.call('workbench/remote/envs.list', '{}', 10000)!
	if res.status != 200 {
		return error('读取远端环境列表失败（HTTP ${res.status}）。')
	}
	decoded := json.decode[RelayEnvsListResponse](res.body)!
	return decoded.environments
}

pub fn collect_relay_directory_bundle(source_dir string, max_files int, max_bytes int) !([]RelayDeployFile, string) {
	root := os.real_path(source_dir)
	if root == '' || !os.is_dir(root) || os.is_link(source_dir) {
		return error('本地目录不存在或无效。')
	}
	limit_files := if max_files > 0 { max_files } else { 512 }
	limit_bytes := if max_bytes > 0 { max_bytes } else { 16 * 1024 * 1024 }
	mut files := []RelayDeployFile{}
	mut total := [0]
	walk_relay_bundle_dir(root, '', limit_files, limit_bytes, mut files, mut total)!
	if files.len == 0 {
		return error('目录中没有可部署文件。')
	}
	files.sort(a.path < b.path)
	mut parts := []string{cap: files.len}
	for f in files {
		parts << '${f.path}:${f.sha256}'
	}
	fingerprint := sha256.hexhash(parts.join('\n'))
	return files, fingerprint
}

fn walk_relay_bundle_dir(root string, rel string, max_files int, max_bytes int, mut files []RelayDeployFile, mut total []int) ! {
	dir := if rel == '' { root } else { os.join_path(root, rel) }
	mut entries := os.ls(dir)!
	entries.sort()
	for name in entries {
		if name in ['.git', '.env', '.env.local', '.env.production', '.runtime', 'node_modules', '.ok', '.desktop-deployments', '.DS_Store', 'id_rsa', 'id_ed25519', '.signing-key'] {
			continue
		}
		if name.ends_with('.pem') || name.ends_with('.key') {
			continue
		}
		sub := if rel == '' { name } else { '${rel}/${name}' }
		full := os.join_path(root, sub)
		if os.is_link(full) {
			continue
		}
		if os.is_dir(full) {
			walk_relay_bundle_dir(root, sub, max_files, max_bytes, mut files, mut total)!
			continue
		}
		if !os.is_file(full) {
			continue
		}
		if files.len >= max_files {
			return error('部署包文件数量超过上限（${max_files}）。')
		}
		bytes := os.read_bytes(full)!
		total[0] += bytes.len
		if total[0] > max_bytes {
			return error('部署包总大小超过上限。')
		}
		files << RelayDeployFile{
			path:        sub
			size:        bytes.len
			sha256:      sha256.sum(bytes).hex()
			data_base64: base64.encode(bytes)
		}
	}
}

pub fn (mut c RelayTargetClient) prepare_deploy(env_id string, source_dir string, max_files int, max_bytes int) !RelayDeployPreview {
	files, fingerprint := collect_relay_directory_bundle(source_dir, max_files, max_bytes)!
	body := json.encode(RelayDeployPreparePayload{
		env_id:             env_id
		source_fingerprint: fingerprint
		files:              files
	})
	res := c.call('workbench/remote/deploy.prepare', body, 30000)!
	if res.status != 200 {
		return error('部署预检失败（HTTP ${res.status}）：${res.body}')
	}
	return json.decode[RelayDeployPreview](res.body)!
}

pub fn (mut c RelayTargetClient) commit_deploy(env_id string, deployment_id string, note string) !RelayDeployResult {
	body := json.encode(RelayDeployCommitPayload{
		env_id:        env_id
		deployment_id: deployment_id
		note:          note
	})
	res := c.call('workbench/remote/deploy.commit', body, 30000)!
	if res.status != 200 {
		return error('发布失败（HTTP ${res.status}）：${res.body}')
	}
	return json.decode[RelayDeployResult](res.body)!
}

pub fn (mut c RelayTargetClient) list_releases(env_id string, limit int) ![]RelayRelease {
	body := json.encode(RelayEnvIdPayload{ env_id: env_id, limit: if limit > 0 { limit } else { 20 } })
	res := c.call('workbench/remote/releases.list', body, 10000)!
	if res.status != 200 {
		return error('读取版本历史失败（HTTP ${res.status}）。')
	}
	decoded := json.decode[RelayReleasesListResponse](res.body)!
	return decoded.releases
}

pub fn (mut c RelayTargetClient) rollback_release(env_id string, release_id string) !RelayDeployResult {
	body := json.encode(RelayRollbackPayload{ env_id: env_id, release_id: release_id })
	res := c.call('workbench/remote/deploy.rollback', body, 15000)!
	if res.status != 200 {
		return error('回滚失败（HTTP ${res.status}）：${res.body}')
	}
	return json.decode[RelayDeployResult](res.body)!
}

pub fn (mut c RelayTargetClient) list_vars(env_id string) ![]RelayEnvVar {
	body := json.encode(RelayEnvIdPayload{ env_id: env_id })
	res := c.call('workbench/remote/vars.list', body, 10000)!
	if res.status != 200 {
		return error('读取环境变量失败（HTTP ${res.status}）。')
	}
	decoded := json.decode[RelayVarsListResponse](res.body)!
	return decoded.variables
}

pub fn (mut c RelayTargetClient) upsert_vars(env_id string, set_items []RelayEnvVarInput, remove_keys []string) ! {
	body := json.encode(RelayVarsUpsertPayload{
		env_id: env_id
		set:    set_items
		remove: remove_keys
	})
	res := c.call('workbench/remote/vars.upsert', body, 10000)!
	if res.status != 200 {
		return error('保存环境变量失败（HTTP ${res.status}）：${res.body}')
	}
}

pub fn (mut c RelayTargetClient) query_logs(env_id string, function_name string, limit int) ![]RelayFunctionLog {
	body := json.encode(RelayLogsQueryPayload{
		env_id:        env_id
		function_name: function_name
		limit:         if limit > 0 { limit } else { 50 }
	})
	res := c.call('workbench/remote/logs.query', body, 10000)!
	if res.status != 200 {
		return error('读取运行日志失败（HTTP ${res.status}）。')
	}
	decoded := json.decode[RelayLogsQueryResponse](res.body)!
	return decoded.logs
}

pub fn (mut c RelayTargetClient) control_takeover(action string, app_id string, accounts []string, lease_id string, ttl_ms int) !string {
	body := json.encode(RelayTakeoverControlPayload{
		action:   action
		app_id:   app_id
		accounts: accounts
		lease_id: lease_id
		ttl_ms:   if ttl_ms > 0 { ttl_ms } else { 900000 }
	})
	res := c.call('debug/control', body, 10000)!
	if res.status != 200 {
		return error('Takeover 控制失败（HTTP ${res.status}）：${res.body}')
	}
	return res.body
}
