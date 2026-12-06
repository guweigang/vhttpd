module host

import time

#include <windows.h>

fn C.MoveFileExW(&u16, &u16, u32) int

// Keep the runtime on the same volume. In particular, never fall back to a
// recursive copy and deletion if another process has the directory open.
fn windows_move_runtime_directory(source string, destination string) ! {
	from := source.replace('/', '\\')
	to := destination.replace('/', '\\')
	mut code := u32(0)
	for attempt in 0 .. 4 {
		if C.MoveFileExW(from.to_wide(), to.to_wide(), 0) != 0 {
			return
		}
		code = C.GetLastError()
		if code !in [u32(C.ERROR_SHARING_VIOLATION), u32(C.ERROR_LOCK_VIOLATION),
			u32(C.ERROR_ACCESS_DENIED)] {
			break
		}
		if attempt < 3 {
			time.sleep(150 * time.millisecond)
		}
	}
	return error_with_code(windows_runtime_move_message(code), int(code))
}

fn windows_runtime_move_message(code u32) string {
	return match code {
		u32(C.ERROR_SHARING_VIOLATION), u32(C.ERROR_LOCK_VIOLATION) {
			'Windows 报告运行包文件正在被占用（错误 ${code}）。请停止使用该版本的 vhttpd，关闭打开该目录的工具后重试。'
		}
		u32(C.ERROR_ACCESS_DENIED) {
			'Windows 拒绝移动运行包（错误 ${code}）。请检查是否有进程占用文件，以及当前账号对运行包库和归档目录的写入权限。'
		}
		else {
			'Windows 无法移动运行包（错误 ${code}）。'
		}
	}
}
