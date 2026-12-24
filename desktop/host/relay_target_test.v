module host

import crypto.sha1
import encoding.base64
import net
import os
import relay
import time

fn mock_ws_read_exact(mut conn net.TcpConn, n int) ![]u8 {
	mut buf := []u8{len: n}
	mut pos := 0
	for pos < n {
		mut chunk := []u8{len: n - pos}
		r := conn.read(mut chunk)!
		if r <= 0 {
			return error('closed')
		}
		copy(mut buf[pos..], chunk[..r])
		pos += r
	}
	return buf
}

fn mock_ws_read_text(mut conn net.TcpConn) !string {
	h := mock_ws_read_exact(mut conn, 2)!
	masked := (h[1] & 0x80) != 0
	mut length := u64(h[1] & 0x7f)
	if length == 126 {
		ext := mock_ws_read_exact(mut conn, 2)!
		length = (u64(ext[0]) << 8) | u64(ext[1])
	} else if length == 127 {
		ext := mock_ws_read_exact(mut conn, 8)!
		length = 0
		for b in ext {
			length = (length << 8) | u64(b)
		}
	}
	mut mask := []u8{}
	if masked {
		mask = mock_ws_read_exact(mut conn, 4)!
	}
	mut body := if length > 0 { mock_ws_read_exact(mut conn, int(length))! } else { []u8{} }
	if masked {
		for i in 0 .. body.len {
			body[i] ^= mask[i % 4]
		}
	}
	return body.bytestr()
}

fn mock_ws_send_text(mut conn net.TcpConn, text string) ! {
	payload := text.bytes()
	mut out := []u8{cap: payload.len + 10}
	out << u8(0x81)
	if payload.len < 126 {
		out << u8(payload.len)
	} else if payload.len <= 65535 {
		out << u8(126)
		out << u8((payload.len >> 8) & 0xff)
		out << u8(payload.len & 0xff)
	} else {
		out << u8(127)
		n := u64(payload.len)
		for shift in [56, 48, 40, 32, 24, 16, 8, 0] {
			out << u8((n >> shift) & 0xff)
		}
	}
	out << payload
	conn.write(out)!
}

fn mock_relay_hub_serve(mut listener net.TcpListener, expected_token string) {
	for _ in 0 .. 2 {
		mut conn := listener.accept() or { return }
		conn.set_read_timeout(5 * time.second)
		conn.set_write_timeout(5 * time.second)
		mut header := []u8{}
		for header.len < 8192 {
			ch := mock_ws_read_exact(mut conn, 1) or { break }
			header << ch
			if header.len >= 4 && header[header.len - 4..].bytestr() == '\r\n\r\n' {
				break
			}
		}
		mut ws_key := ''
		for line in header.bytestr().split('\r\n') {
			if line.to_lower().starts_with('sec-websocket-key:') {
				ws_key = line.all_after(':').trim_space()
			}
		}
		accept := base64.encode(sha1.sum((ws_key + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').bytes()))
		conn.write('HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${accept}\r\n\r\n'.bytes()) or {
			conn.close() or {}
			continue
		}
		raw_hello := mock_ws_read_text(mut conn) or {
			conn.close() or {}
			continue
		}
		hello := relay.decode_frame(raw_hello) or {
			conn.close() or {}
			continue
		}
		if (hello.headers['authorization'] or { '' }) != 'Bearer ${expected_token}' {
			err_frame := relay.WireFrame{
				version:    relay.wire_version
				kind:       .error
				id:         'relay-err'
				trace_id:   hello.trace_id
				channel_id: 'auth'
				body:       'unauthorized'
			}
			mock_ws_send_text(mut conn, relay.encode_frame(err_frame) or { '' }) or {}
			conn.close() or {}
			continue
		}
		ack := relay.WireFrame{
			version:  relay.wire_version
			kind:     .hello_ack
			id:       'ack-1'
			trace_id: hello.trace_id
			metadata: {
				'relay_id':     'workbench'
				'node_id':      hello.metadata['node_id'] or { '' }
				'principal_id': 'usr_dev1'
			}
		}
		mock_ws_send_text(mut conn, relay.encode_frame(ack) or { '' }) or {
			conn.close() or {}
			continue
		}
		for {
			raw := mock_ws_read_text(mut conn) or { break }
			req := relay.decode_frame(raw) or { break }
			if req.kind != .open {
				continue
			}
			body := match req.route {
				'workbench/remote/capabilities' {
					'{"protocol_version":1,"mode":"managed_env","deploy_kind":"directory_bundle","provider_name":"vxcloud","principal":{"id":"usr_dev1","email":"dev@example.com","name":"Dev"},"capabilities":["envs","deploy","rollback","vars","logs","takeover"],"limits":{"max_bundle_bytes":16777216,"max_bundle_files":512}}'
				}
				'workbench/remote/envs.list' {
					'{"environments":[{"env_id":"env_1","project_id":"prj_1","project_name":"Shop","env_name":"prod","active_release_id":"rel_1","public_base_url":"https://vxcloud.example.com/v1/env_1","status":"active"}]}'
				}
				'workbench/remote/deploy.prepare' {
					'{"deployment_id":"dep_1","env_id":"env_1","artifact_sha256":"abc","functions":["hello"],"files":[{"path":"cloudfunctions/hello/index.js","action":"add","size":24,"sha256":"abc"}]}'
				}
				'workbench/remote/deploy.commit' {
					'{"deployment_id":"dep_1","env_id":"env_1","release_id":"rel_2","active_release_id":"rel_2","status":"completed"}'
				}
				'workbench/remote/releases.list' {
					'{"releases":[{"release_id":"rel_2","artifact_sha256":"abc","functions":["hello"],"note":"v2","active":true},{"release_id":"rel_1","artifact_sha256":"old","functions":["hello"],"note":"v1","active":false}]}'
				}
				'workbench/remote/deploy.rollback' {
					'{"env_id":"env_1","release_id":"rel_1","active_release_id":"rel_1","status":"completed"}'
				}
				'workbench/remote/vars.list' {
					'{"variables":[{"key":"WECHAT_APP_ID","value_preview":"wx123","is_secret":false,"configured":true,"system":true}]}'
				}
				'workbench/remote/vars.upsert' {
					'{"ok":true}'
				}
				'workbench/remote/logs.query' {
					'{"logs":[{"log_id":"log_1","env_id":"env_1","function_name":"hello","request_id":"r1","status":200,"duration_ms":12}]}'
				}
				'debug/control' {
					'{"active":true,"lease_id":"lease_1","app_id":"env_1","accounts":["op_1"]}'
				}
				else {
					'{"error":"unknown"}'
				}
			}
			resp := relay.WireFrame{
				version:       relay.wire_version
				kind:          .data
				id:            'relay-response:${req.id}'
				trace_id:      req.trace_id
				channel_id:    req.channel_id
				exchange_kind: 'response'
				metadata:      {
					'status':      '200'
					'response_to': req.id
				}
				body:          body
			}
			mock_ws_send_text(mut conn, relay.encode_frame(resp) or { '' }) or { break }
		}
		conn.close() or {}
	}
}

fn test_relay_target_client_end_to_end_protocol() ! {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	defer { listener.close() or {} }
	addr := listener.addr()!.str()
	spawn mock_relay_hub_serve(mut listener, 'vxc_pat_valid')

	// Wrong token must be rejected.
	mut rejected := false
	connect_relay_target('ws://${addr}/relay', 'workbench', 'bad-token') or { rejected = true }
	assert rejected

	mut client := connect_relay_target('ws://${addr}/relay', 'workbench', 'vxc_pat_valid')!
	defer { client.close() }
	assert client.principal_id == 'usr_dev1'

	caps := client.fetch_capabilities()!
	assert caps.mode == 'managed_env'
	assert caps.deploy_kind == 'directory_bundle'
	assert 'deploy' in caps.capabilities

	envs := client.list_environments()!
	assert envs.len == 1
	assert envs[0].env_id == 'env_1'

	// Prepare temporary directory with secret file that must be excluded.
	tmp := os.join_path(os.temp_dir(), 'wb-relay-bundle-${os.getpid()}-${time.now().unix_micro()}')
	os.mkdir_all(os.join_path(tmp, 'cloudfunctions', 'hello'))!
	defer { os.rmdir_all(tmp) or {} }
	os.write_file(os.join_path(tmp, 'cloudfunctions', 'hello', 'index.js'), 'exports.main = () => 42;')!
	os.write_file(os.join_path(tmp, '.env'), 'SECRET=never-upload')!
	files, _ := collect_relay_directory_bundle(tmp, 100, 1024 * 1024)!
	assert files.len == 1
	assert files[0].path == 'cloudfunctions/hello/index.js'

	preview := client.prepare_deploy('env_1', tmp, 100, 1024 * 1024)!
	assert preview.deployment_id == 'dep_1'
	assert preview.functions == ['hello']

	committed := client.commit_deploy('env_1', preview.deployment_id, 'v2')!
	assert committed.release_id == 'rel_2'

	releases := client.list_releases('env_1', 10)!
	assert releases.len == 2

	rolled := client.rollback_release('env_1', 'rel_1')!
	assert rolled.active_release_id == 'rel_1'

	vars := client.list_vars('env_1')!
	assert vars.len == 1
	assert vars[0].key == 'WECHAT_APP_ID'
	client.upsert_vars('env_1', [RelayEnvVarInput{ key: 'GREETING', value: 'hi' }], [])!

	logs := client.query_logs('env_1', '', 20)!
	assert logs.len == 1
	assert logs[0].function_name == 'hello'

	tk := client.control_takeover('start', 'env_1', ['op_1'], '', 60000)!
	assert tk.contains('"active":true')
}
