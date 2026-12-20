module ws

import net
import socket_runtime
import net.websocket
import sync
import time

#include "@VMODROOT/src/ws/handshake_callback_scope.h"
#flag @VMODROOT/src/ws/handshake_callback_scope.c

fn C.vhttpd_ws_handshake_set(voidptr)
fn C.vhttpd_ws_handshake_get() voidptr

$if gcboehm ? {
	#include <gc/gc.h>
	fn C.GC_reachable_here(voidptr)
}

// Sessions and asynchronous writes reserve before spawn. Only the serving
// scope closes original sockets; cancellation owns separate CLOEXEC handles.
@[heap]
pub struct IngressOwner {
mut:
	mu     sync.Mutex
	closed bool
	next   u64
	runs   map[u64]&IngressRun
	writes map[u64]ActiveWrite
	watching bool
	write_timeout time.Duration = 5 * time.second
}

@[heap]
pub struct IngressRun {
	owner &IngressOwner @[required]
	id    u64
mut:
	mu       sync.Mutex
	stopping bool
	done     bool
	handles  []int
	tls      bool
}

pub fn (mut owner IngressOwner) reserve() ?&IngressRun {
	owner.mu.@lock()
	defer { owner.mu.unlock() }
	if owner.closed { return none }
	owner.next++
	run := &IngressRun{ owner: &owner, id: owner.next }
	owner.runs[run.id] = run
	return run
}

pub fn (mut run IngressRun) attach(fd int) bool {
	return run.attach_socket(fd, false)
}

pub fn (mut run IngressRun) attach_tls(fd int) bool {
	return run.attach_socket(fd, true)
}

fn (mut run IngressRun) attach_socket(fd int, tls bool) bool {
	run.mu.@lock()
	defer { run.mu.unlock() }
	if run.stopping || run.done { return false }
	owned := socket_runtime.retain(fd) or { return false }
	run.handles << owned
	run.tls = run.tls || tls
	return true
}

pub fn (mut run IngressRun) child() ?&IngressRun {
	mut owner := run.owner
	mut task := owner.reserve() or { return none }
	run.mu.@lock()
	attached := !run.stopping && !run.done && run.handles.len > 0 && task.attach_socket(run.handles[0], run.tls)
	run.mu.unlock()
	if !attached {
		task.finish()
		return none
	}
	return task
}

pub fn (mut run IngressRun) stopped() bool {
	run.mu.@lock()
	defer { run.mu.unlock() }
	return run.stopping
}

pub fn (mut run IngressRun) request_stop() {
	run.mu.@lock()
	defer { run.mu.unlock() }
	run.stopping = true
	for fd in run.handles { net.shutdown(fd) }
}

// Called after native callbacks, hub cleanup and original socket release.
pub fn (mut run IngressRun) finish() {
	run.mu.@lock()
	if run.done {
		run.mu.unlock()
		return
	}
	for fd in run.handles { net.close(fd) or {} }
	run.handles.clear()
	run.stopping = true
	run.done = true
	run.mu.unlock()
	mut owner := run.owner
	owner.mu.@lock()
	owner.runs.delete(run.id)
	owner.mu.unlock()
}

pub fn (mut owner IngressOwner) request_stop() {
	owner.mu.@lock()
	defer { owner.mu.unlock() }
	owner.closed = true
	for _, mut run in owner.runs { run.request_stop() }
}

pub fn (mut owner IngressOwner) wait() {
	for {
		owner.mu.@lock()
		empty := owner.runs.len == 0 && !owner.watching
		owner.mu.unlock()
		if empty { return }
		time.sleep(time.millisecond)
	}
}

pub fn (mut owner IngressOwner) active() int {
	owner.mu.@lock()
	defer { owner.mu.unlock() }
	return owner.runs.len
}

// A close task sends through its own retained descriptor, then wakes the sole
// reader. It never calls Client.close concurrently with that reader's cleanup.
fn (run &IngressRun) writer_conn() &net.TcpConn {
	fd := run.handles[0]
	return &net.TcpConn{
		sock:        net.TcpSocket{ Socket: net.Socket{ handle: fd } }
		handle:      fd
		is_blocking: true
	}
}

fn (mut run IngressRun) write_client_close(client &websocket.Client, code int, reason string) {
	if run.stopped() || (client.is_ssl && !run.tls) { return }
	// This immutable pre-listen snapshot retains the shared write lock/state and protocol role.
	// Only the writer's TCP reference changes; it never closes the native Client.
	mut writer := *client
	if !run.tls { writer.conn = run.writer_conn() }
	text := if reason.len <= 123 { reason } else { '' }
	mut payload := [u8(code >> 8), u8(code & 255)]
	payload << text.bytes()
	writer.write(payload, .close) or {}
}

// The SDK permits one accept callback. Keep capture there and application
// publication in on_attached, after the upgrade response succeeds.
pub fn managed_server() (&websocket.Server, &HandshakeClient) {
	mut server := websocket.new_server(.ip, 0, '')
	server.on_connect(managed_capture_client) or { panic(err) }
	return server, &HandshakeClient{}
}

// The accept hook runs synchronously inside handle_handshake. A static hook
// avoids a native closure retaining every completed client's buffer/callbacks.
fn managed_capture_client(mut sc websocket.ServerClient) !bool {
	ref := C.vhttpd_ws_handshake_get()
	if ref == unsafe { nil } { return false }
	mut captured := unsafe { &HandshakeClient(ref) }
	captured.client = sc.client
	return true
}

pub fn managed_handshake(mut server websocket.Server, mut conn net.TcpConn, key string, captured &HandshakeClient) ! {
	mut ingress := IngressConnection.tcp(conn)
	managed_ingress_handshake(mut server, mut ingress, key, captured)!
}

pub fn managed_ingress_handshake(mut server websocket.Server, mut conn IngressConnection, key string, captured &HandshakeClient) ! {
	previous := C.vhttpd_ws_handshake_get()
	C.vhttpd_ws_handshake_set(voidptr(captured))
	defer {
		mut owner := unsafe { captured }
		if mut client := owner.client {
			// close() prepares a TLS context for a possible reconnect, including
			// plain ws:// clients. This accepted client will never reconnect.
			client.dispose()
		} else {
			conn.close() or {}
		}
		owner.client = none
		C.vhttpd_ws_handshake_set(previous)
		// C thread-local pointers are not Boehm roots. Keep the V owner live
		// through the entire synchronous handshake and its cleanup.
		$if gcboehm ? {
			C.GC_reachable_here(voidptr(captured))
		}
	}
	conn.handshake(mut server, key)!
}

@[heap]
pub struct HandshakeClient {
mut:
	client ?&websocket.Client
}
