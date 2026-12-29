module socket_runtime

import net
import time

fn test_retained_alias_outlives_original_and_interrupts_the_same_connection() ! {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	defer { listener.close() or {} }
	mut client := net.dial_tcp(listener.addr()!.str())!
	defer { client.close() or {} }
	mut accepted := listener.accept()!
	client.set_read_timeout(time.second)
	alias := retain(accepted.sock.handle)!
	defer { net.close(alias) or {} }
	assert alias != accepted.sock.handle
	accepted.close()!
	// Closing the original must not close the shared connection.
	client.write_string('still connected')!
	net.shutdown(alias)
	mut buffer := [32]u8{}
	count := client.read(mut buffer) or {
		assert !err.msg().contains('timed out'), err.msg()
		return
	}
	assert count == 0, 'shutdown of the retained alias did not wake the reader'
}

fn test_failed_duplicate_does_not_publish_a_handle() {
	duplicate(-1) or { return }
	assert false, 'invalid descriptor retained'
}

fn test_readable_mask_distinguishes_pending_data_timeout_and_eof() ! {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	defer { listener.close() or {} }
	mut client := net.dial_tcp(listener.addr()!.str())!
	mut peer := listener.accept()!
	defer { peer.close() or {} }
	fds := [listener.sock.handle, peer.sock.handle]
	assert wait_readable(fds, 1)! == 0
	client.write_string('x')!
	assert wait_readable(fds, 1000)! == 2
	mut data := []u8{len: 1}
	peer.read(mut data)!
	client.close()!
	assert wait_readable(fds, 1000)! == 2
	if _ := wait_readable([]int{len: 65}, 1) {
		assert false
	}
}

fn test_readable_mask_preserves_high_stream_slots() ! {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	defer { listener.close() or {} }
	mut client := net.dial_tcp(listener.addr()!.str())!
	defer { client.close() or {} }
	mut peer := listener.accept()!
	defer { peer.close() or {} }
	// A poll set contains one entry per descriptor. Some kernels
	// coalesce repeated entries for the same fd.
	mut fds := []int{cap: 64}
	defer {
		for fd in fds { net.close(fd) or {} }
	}
	for i in 0 .. 64 {
		fds << retain(if i in [32, 63] { peer.sock.handle } else { listener.sock.handle })!
	}
	client.write_string('x')!
	mask := wait_readable(fds, 1000)!
	assert mask == (u64(1) << 32) | (u64(1) << 63)
}
