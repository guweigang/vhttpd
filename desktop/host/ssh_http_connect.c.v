module host

$if !windows {
import net
import net.http
import os

#include <unistd.h>
#include <errno.h>

fn C.read(int, voidptr, u64) i64

// Read directly from the pipe. Buffered fread waits to fill a block and
// would stall small SSH packets, including the initial client banner.
fn ssh_connect_upload(mut conn net.TcpConn) {
	defer { net.shutdown(conn.handle, how: .write) }
	mut buffer := []u8{len: 16384}
	for {
		n := C.read(0, buffer.data, u64(buffer.len))
		if n < 0 && C.errno == C.EINTR { continue }
		if n <= 0 { return }
		conn.write(buffer[..int(n)]) or { return }
	}
}

pub fn run_ssh_http_connect(target_host string, port int) ! {
	if !valid_proxy_ssh_target(target_host, port) { return error('SSH 代理目标无效。') }
	proxy := os.getenv('VHTTPD_SSH_CONNECT_PROXY')
	http_connect_proxy(proxy)!
	// Do not surface the proxy URL or arbitrary text returned by the proxy.
	mut conn := http.dial_tcp_via_proxy(proxy, proxy_authority(target_host, port)) or {
		return error('HTTP 代理未能建立 SSH 隧道。请检查代理地址和 CONNECT 权限。')
	}
	conn.set_read_timeout(net.no_timeout)
	conn.set_write_timeout(net.no_timeout)
	spawn ssh_connect_upload(mut conn)
	mut stdout := os.stdout()
	mut buffer := []u8{len: 16384}
	for {
		n := conn.read(mut buffer) or { return }
		if n == 0 { return }
		unsafe { stdout.write_full_buffer(buffer.data, u32(n))! }
		stdout.flush()
	}
}
}
