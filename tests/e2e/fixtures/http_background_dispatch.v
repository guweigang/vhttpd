module main

import net.http
import os
import time
import veb

struct Context {
	veb.Context
}

struct App {}

fn (a &App) background_http_request(req http.Request, fd int) bool {
	return fd >= 0 && req.url.starts_with('/slow')
}

@['/slow'; post]
fn (mut app App) slow(mut ctx Context) veb.Result {
	time.sleep(450 * time.millisecond)
	return ctx.text(ctx.req.data)
}

@['/fast'; get]
fn (mut app App) fast(mut ctx Context) veb.Result {
	return ctx.text('fast')
}

fn main() {
	mut app := &App{}
	veb.run_at[App, Context](mut app, host: '127.0.0.1', port: os.args[1].int(),
		http_workers: 1, show_startup_message: false) or { panic(err) }
}
