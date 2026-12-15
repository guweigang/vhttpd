// CI-only driver. The normal Workbench never enters it.
module main

import host
import os
import time
import ui

#flag windows -lpsapi
#include "@VMODROOT/desktop/ci/workbench_log_memory.h"

struct C.workbench_log_resources {
	bytes   u64
	handles u32
	gdi     u32
	user    u32
}

fn C.workbench_log_sample(&C.workbench_log_resources) int

struct WorkbenchLogRegression {
mut:
	phase        string = 'idle'
	cycle        int
	due          i64
	opened_epoch i64
	samples      []C.workbench_log_resources
}

__global workbench_log_regression = WorkbenchLogRegression{}

fn workbench_log_fixture(project int) host.RuntimeWorkspace {
	now := time.now().unix()
	mut events := []host.RuntimeEvent{cap: 480}
	for row in 0 .. 480 {
		events << host.RuntimeEvent{
			kind:    'LOG-FIXTURE'
			at_unix: now
			fields:  {
				'message': 'Fixture ${project}/${now}/${row:04}  endpoint queue worker latency response payload'
			}
		}
	}
	return host.RuntimeWorkspace{ known: true, events: events }
}

fn workbench_log_regression_tick(mut app Workshop) {
	out := os.getenv('VHTTPD_WORKBENCH_LOG_REGRESSION')
	if out == '' || isnil(ui.native_window_handle()) || app.projects.len != 2 || app.snapshot.sequence < app.sequence {
		return
	}
	now := time.ticks()
	mut test := &workbench_log_regression
	if now < test.due { return }
	match test.phase {
		'idle' {
			require_log_regression(ui.text('workspace_logs') == '', 'Native log view remained mounted after leaving Logs')
			mut sample := C.workbench_log_resources{}
			require_log_regression(C.workbench_log_sample(&sample) == 1, 'Could not sample native Workbench resources')
			test.samples << sample
			// The first cycles warm font, native text layout and allocator caches.
			println('log idle cycle=${test.cycle} bytes=${sample.bytes} handles=${sample.handles} gdi=${sample.gdi} user=${sample.user}')
			if test.cycle == 8 {
				baseline := test.samples[3]
				mut lowest_tail_bytes := test.samples[6].bytes
				for settled in test.samples[6..] {
					require_log_regression(settled.bytes <= baseline.bytes + 48 * 1024 * 1024,
						'Idle memory exceeded the post-warmup budget')
					if settled.bytes < lowest_tail_bytes {
						lowest_tail_bytes = settled.bytes
					}
					require_log_regression(settled.bytes <= lowest_tail_bytes + 12 * 1024 * 1024,
						'Idle memory continued growing in the final cycles')
					require_log_regression(settled.handles <= baseline.handles + 12, 'Idle handle or descriptor count kept growing')
					require_log_regression(settled.gdi <= baseline.gdi + 8, 'Idle GDI object count kept growing')
					require_log_regression(settled.user <= baseline.user + 8, 'Idle USER object count kept growing')
				}
				os.write_file(os.join_path(out, 'passed'), '8 project switches and log open/close cycles\n') or { panic(err) }
				quit_workbench()
				return
			}
			app.choose_project(1 - app.selected)
			test.phase = 'open'
		}
		'open' {
			app.handle_workspace_event('workspace_tab_logs')
			test.opened_epoch = time.now().unix()
			test.phase = 'live'
			test.due = now + 1500
		}
		'live' {
			text := ui.text('workspace_logs')
			require_log_regression(text.contains('Fixture ${app.selected}/') && text.contains('/0479'), 'Native log control did not show the selected project and all 480 rows')
			require_log_regression(!text.contains('Fixture ${app.selected}/${test.opened_epoch}/'), 'Native log text did not update while the panel was open')
			$if windows {
				if test.cycle == 0 {
					app.handle_workspace_event('workspace_logs_pause')
					os.write_file(os.join_path(out, 'drag-ready'), '') or { panic(err) }
					test.phase = 'drag'
					return
				}
			}
			app.handle_workspace_event('workspace_tab_environment')
			test.phase = 'idle'
			test.cycle++
			test.due = now + 3500
		}
		'drag' {
			if !os.exists(os.join_path(out, 'drag-passed')) { return }
			app.handle_workspace_event('workspace_tab_environment')
			test.phase = 'idle'
			test.cycle++
			test.due = now + 3500
		}
		else { panic('Invalid Workbench log regression state') }
	}
}

fn require_log_regression(condition bool, message string) {
	if !condition {
		panic(message)
	}
}
