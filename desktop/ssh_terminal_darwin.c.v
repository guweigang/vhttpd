module main

#flag darwin -framework AppKit
#flag darwin -framework WebKit
#flag darwin -fno-objc-arc
#flag darwin @VMODROOT/desktop/ssh_terminal_darwin.m
#include "@VMODROOT/desktop/ssh_terminal_darwin.h"

fn C.vhttpd_ssh_terminal_open(&char, &char, &char, int, &char, int) int
fn C.vhttpd_ssh_terminal_disconnect(&char)
fn C.vhttpd_ssh_terminal_close()
