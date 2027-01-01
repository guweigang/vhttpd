module executor

$if macos {
	import os
	#include "@VMODROOT/src/executor/vjsx_http_thread.h"
	fn C.vhttpd_http_override() voidptr
	fn C.vhttpd_http_restore(voidptr)
}

$if vjsx_host_profile ? {
	$if !gcboehm ? {
		$compile_error('vjsx_host_profile requires Boehm GC')
	}
	#include "@VMODROOT/src/executor/vjsx_host_profile.h"
	fn C.vh_install_host_probe(voidptr) int
	fn C.vh_qos_delta(int)
}

fn begin_vjsx_http_thread() voidptr {
	$if macos {
		if os.getenv('VHTTPD_VJSX_HTTP_QOS') == 'user_initiated' {
			token := C.vhttpd_http_override()
			$if vjsx_host_profile ? {
				if token != unsafe { nil } { C.vh_qos_delta(1) }
			}
			return token
		}
	}
	return unsafe { nil }
}

fn end_vjsx_http_thread(token voidptr) {
	$if macos {
		if token != unsafe { nil } {
			C.vhttpd_http_restore(token)
			$if vjsx_host_profile ? { C.vh_qos_delta(-1) }
		}
	}
}
