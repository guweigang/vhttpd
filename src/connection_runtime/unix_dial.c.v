module connection_runtime

import net
import socket_runtime
import net.unix
import time

// Own the candidate from allocation through connect and wrapper creation.
// unix.connect_stream returns from failed connect without closing its socket.
pub fn dial_unix(path string) !&unix.StreamConn {
	return dial_unix_timeout(path, 30 * time.second)
}

pub fn dial_unix_timeout(path string, timeout time.Duration) !&unix.StreamConn {
	if timeout <= 0 { return error('unix_connect_timeout') }
	// Match the SDK's portable Unix path limit and reject truncated destinations.
	if path.len == 0 || path.contains('\x00') { return error('invalid Unix socket path') }
	if path.len >= 104 { return error('Socket path too long! Max length: 103 chars.') }
	addresses := net.resolve_addrs(path, .unix, .tcp)!
	address := addresses[0]
	fd := $if is_coroutine ? {
		net.socket_error(C.photon_socket(i32(net.AddrFamily.unix), i32(net.SocketType.tcp), 0))!
	} $else {
		net.socket_error(C.socket(i32(net.AddrFamily.unix), i32(net.SocketType.tcp), 0))!
	}
	mut transferred := false
	defer { if !transferred { net.close(fd) or {} } }
	socket_runtime.protect(fd)!
	// StreamConn only polls its read/write deadlines after EWOULDBLOCK.
	$if is_coroutine ? {
		net.socket_error(C.photon_connect(i32(fd), voidptr(&address), address.len(), timeout))!
		net.set_blocking(fd, false)!
	} $else {
		net.set_blocking(fd, false)!
		if C.connect(i32(fd), voidptr(&address), address.len()) < 0 {
			code := net.error_code()
			// Linux AF_UNIX returns EAGAIN on backlog saturation. There is
			// no pending connection in that case, even if SO_ERROR is zero.
			$if linux {
				if code == int(net.error_ewouldblock) { return error_with_code('unix_connect_busy', code) }
			}
			if !socket_runtime.connect_pending(code) { net.wrap_error(code)! }
			deadline := time.sys_mono_now() + i64(timeout)
			for {
				left := deadline - time.sys_mono_now()
				if left <= 0 { return error('unix_connect_timeout') }
				if socket_runtime.wait_writable(fd, int((left + 999999) / 1000000))! { break }
			}
			status := socket_runtime.connect_error(fd)!
			if status != 0 { net.wrap_error(status)! }
		}
	}
	socket := unix.stream_socket_from_handle(fd)!
	mut conn := &unix.StreamConn{ sock: *socket }
	// Preserve the SDK's default I/O timeouts; request dispatch may override them.
	conn.set_read_timeout(30 * time.second)
	conn.set_write_timeout(30 * time.second)
	transferred = true
	return conn
}
