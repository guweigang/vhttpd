@[has_globals]
module main

import os
import time
import ui2

#include <windows.h>
#include "@VMODROOT/desktop/ci/windows_display_probe.h"

fn C.vhttpd_probe_unchanged_children(voidptr, int) int
fn C.vhttpd_probe_edit_needs_repaint(voidptr) int
fn C.vhttpd_probe_multiline_text(voidptr, &u16, int) int
fn C.vhttpd_probe_multiline_copy(voidptr, &u16) int

const description_prefix = '所属运行环境：default\n\n描述：中文😀\n'
const description_tail = '监听入口\nhttp · 127.0.0.1:58274\n执行器\nmyhttp · vjsx'

__global (
	calls          int
	first_count    int
	initial_frames u64
	polling        bool
	local_change   int
	description_text string = description_prefix + description_tail
	multiline_mode bool
)

fn build_probe() ui2.Element {
	calls++
	if calls == 1 { probe_phase('initial screen build') }
	if multiline_mode {
		return ui2.screen(0xffffff, [
			ui2.text_field('input', 'Placeholder', 'editable', ui2.rect(20, 80, 400, 36), ui2.BoxStyle{}, ui2.TextStyle{}, 0),
			ui2.Element{...ui2.text_area('description', description_text, ui2.rect(20, 140, 550, 150), ui2.BoxStyle{}, ui2.TextStyle{}), readonly: true},
			ui2.text_area('editor', '编辑区\n初始', ui2.rect(20, 310, 550, 100), ui2.BoxStyle{}, ui2.TextStyle{}),
		])
	}
	frames, skipped := ui2.windows_poll_refresh_stats()
	if polling && calls - first_count == 6 && (frames != initial_frames || skipped < 4) {
		probe_fail('unchanged polling repainted native controls')
	}
	if polling && calls - first_count == 9 {
		if frames != initial_frames + 1 {
			probe_fail('changed polling failed to update native controls')
		}
		os.write_file(os.getenv('VHTTPD_WINDOWS_PROBE_READY'), 'native HWND, unchanged explicit refresh, isolated caption/page repaint, and unchanged/changed polling passed') or { probe_fail(err.msg()) }
	}
	return ui2.screen(0xffffff, [
		ui2.label(if local_change == 2 { 'other-page-title' } else { 'title' }, if polling && calls - first_count >= 6 {
			'Updated · 更新'
		} else {
			if local_change == 1 { 'Changed · 已修改' } else { 'Stable · 稳定' }
		}, ui2.rect(20, 20, 550, 40), ui2.TextStyle{ size: 15 }),
		ui2.text_field('input', 'editable', '', ui2.rect(20, 80, 400, 36), ui2.BoxStyle{}, ui2.TextStyle{}, 0),
	])
}

fn event(_ string) {}

fn probe_phase(message string) {
	os.write_file(os.getenv('VHTTPD_WINDOWS_PROBE_READY') + '.progress', message) or {}
}

fn probe_fail(message string) {
	os.write_file(os.getenv('VHTTPD_WINDOWS_PROBE_READY') + '.failure', message) or {}
	eprintln(message)
	exit(1)
}

fn probe_require(condition bool, message string) {
	if !condition { probe_fail(message) }
}

fn probe_utf16_length(text string) int {
	mut length := 0
	for r in text.runes() { length += if r > 0xffff { 2 } else { 1 } }
	return length
}

fn assert_multiline_text(handle voidptr, id string, expected string, readonly bool) {
	actual := ui2.text(id)
	if actual != expected {
		probe_fail('${id}: text mismatch: expected=${expected.bytes().hex()} actual=${actual.bytes().hex()}')
	}
	wide := expected.to_wide()
	matched := C.vhttpd_probe_multiline_text(handle, wide, if readonly { 1 } else { 0 })
	unsafe { free(wide) }
	probe_require(matched == 1, '${id}: native visual lines or read-only style did not match (code=${matched})')
}

fn verify_multiline_controls(handle voidptr) {
	probe_phase('initial multiline text')
	probe_require(ui2.text('input') == 'editable', 'single-line fixture has an unexpected initial value')
	expected := (description_prefix + description_tail).replace('\n', '\r\n')
	assert_multiline_text(handle, 'description', expected, true)
	selected := '监听入口\r\nhttp · 127.0.0.1:58274'
	start := probe_utf16_length(description_prefix.replace('\n', '\r\n'))
	probe_phase('UTF-16 selection')
	ui2.text_area_set_selection('description', start, probe_utf16_length(selected))
	probe_require(ui2.text_area_caret('description') == start, 'UTF-16 selection start mismatch')
	probe_require(ui2.text_area_selection_length('description') == probe_utf16_length(selected), 'UTF-16 selection length mismatch')
	probe_phase('native clipboard copy')
	wide := selected.to_wide()
	copied := C.vhttpd_probe_multiline_copy(handle, wide)
	unsafe { free(wide) }
	probe_require(copied == 1, 'copy lost Chinese text, UTF-16 selection offsets or CRLF (code=${copied})')
	probe_phase('empty update')
	ui2.set_text('description', '')
	assert_multiline_text(handle, 'description', '', true)
	mixed := '来源：本地配置\r\n\n本地源码：C:\\应用\\myhttp\\main.mjs\r执行器\nmyhttp · vjsx'
	mixed_expected := '来源：本地配置\r\n\r\n本地源码：C:\\应用\\myhttp\\main.mjs\r\n执行器\r\nmyhttp · vjsx'
	probe_phase('mixed line-ending update')
	ui2.set_text('description', mixed)
	assert_multiline_text(handle, 'description', mixed_expected, true)
	probe_phase('canonical line-ending update')
	ui2.set_text('description', mixed_expected)
	assert_multiline_text(handle, 'description', mixed_expected, true)
	description_text = '本地源码：C:\\应用\\' + 'long-path-segment\\'.repeat(20) + 'main.mjs\n\n资源绑定\n未声明资源绑定\n请求管线\nmyhttp.http → myhttp'
	probe_phase('declarative long-path update')
	ui2.refresh()
	assert_multiline_text(handle, 'description', description_text.replace('\n', '\r\n'), true)
	assert_multiline_text(handle, 'editor', '编辑区\r\n初始', false)
	probe_phase('editable insertion')
	ui2.text_area_set_caret('editor', probe_utf16_length(ui2.text('editor')))
	ui2.insert_text_area_text('editor', '\n新增\r\n\r结尾')
	assert_multiline_text(handle, 'editor', '编辑区\r\n初始\r\n新增\r\n\r\n结尾', false)
	probe_require(ui2.text('input') == 'editable', 'single-line input unexpectedly changed')
	probe_phase('multiline state after explicit refresh')
	caret := ui2.text_area_caret('editor')
	ui2.refresh()
	assert_multiline_text(handle, 'description', description_text.replace('\n', '\r\n'), true)
	assert_multiline_text(handle, 'editor', '编辑区\r\n初始\r\n新增\r\n\r\n结尾', false)
	probe_require(ui2.text_area_caret('editor') == caret, 'refresh moved the editor caret')
}

fn ready(handle voidptr) {
	if multiline_mode {
		verify_multiline_controls(handle)
		os.write_file(os.getenv('VHTTPD_WINDOWS_PROBE_READY'), 'PASS native multiline creation, updates, blank lines, long paths, insertion, copy, UTF-16 selections and state after refresh') or { probe_fail(err.msg()) }
		return
	}
	if C.vhttpd_probe_unchanged_children(handle, 1) < 2 {
		probe_fail('native refresh probe has no controls')
	}
	ui2.refresh()
	if C.vhttpd_probe_unchanged_children(handle, 0) != 0 {
		probe_fail('unchanged explicit refresh invalidated native controls')
	}
	for change in [1, 2] {
		C.vhttpd_probe_unchanged_children(handle, 1)
		local_change = change
		ui2.refresh()
		if C.vhttpd_probe_unchanged_children(handle, 0) == 0 {
			probe_fail('changed caption did not request repaint')
		}
		if C.vhttpd_probe_edit_needs_repaint(handle) != 0 {
			probe_fail('caption or page update invalidated an unrelated native input')
		}
	}
	first_count = calls
	frames, _ := ui2.windows_poll_refresh_stats()
	initial_frames = frames
	polling = true
	spawn poll_probe()
}

fn poll_probe() {
	for _ in 0 .. 12 {
		time.sleep(100 * time.millisecond)
		ui2.request_poll_refresh()
	}
}

fn main() {
	multiline_mode = '--multiline' in os.args
	probe_phase('starting native window')
	ui2.on_window_ready(ready)
	ui2.run_window(if multiline_mode { 'Windows multiline probe' } else { 'Windows repaint probe' }, 640, if multiline_mode { 500 } else { 320 }, build_probe, event)
}
