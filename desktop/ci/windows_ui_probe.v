module main

import os
import ui

fn probe_window() ui.Element {
 return ui.Element{kind:.view, frame:ui.rect(0,0,640,320), children:[
  ui.Element{kind:.label, text:'vhttpd Windows · 原生 ui 构建探测', frame:ui.rect(20,20,590,35)},
  ui.Element{kind:.text_field, id:'name', text:'Windows preview', frame:ui.rect(20,75,590,36)},
  ui.Element{kind:.text_field, id:'password', secure:true, placeholder:'密码输入框（仅用于构建探测）', frame:ui.rect(20,125,590,36)},
  ui.Element{kind:.button, id:'close', text:'关闭', frame:ui.rect(20,190,100,36)},
 ]}
}

fn probe_event(id string) {
 if id == 'close' { ui.quit() }
}

fn probe_ready(handle voidptr) {
 if handle == unsafe { nil } { panic('Windows native window handle missing') }
 marker := os.getenv('VHTTPD_WINDOWS_PROBE_READY')
 if marker != '' { os.write_file(marker, 'native HWND ready') or { panic(err) } }
}

fn main() {
 ui.on_window_ready(probe_ready)
 ui.run_window('vhttpd Windows ui probe',640,320,probe_window,probe_event)
}
