module main

import host
import math
import time
import ui2

const server_metrics_modal_id = 'server_metrics_modal'

struct ServerMetricPoint {
	at    string
	rates host.ServerMetricsRates
}

struct ServerMonitor {
mut:
	session     string
	reply       chan host.ServerMetricsReply
	next_sample i64
	pending     bool
	latest      host.ServerMetrics
	last_seen   string
	error       string
	disk_tab    bool
	history     []ServerMetricPoint
}

fn (app &Workshop) can_monitor_server() bool {
	state := app.server_snapshot
	return app.server_page_selected() && state.supports_host_metrics()
		&& state.server_id == app.remote_id && state.server == app.server_form()
}

fn (app &Workshop) server_monitor_open() bool {
	return app.server_monitor.session != ''
}

fn (mut app Workshop) handle_server_monitor_event(event string) bool {
	match event {
		'server_metrics_open' {
			if app.can_monitor_server() && !app.server_busy && !app.server_snapshot.busy {
				app.environment_menu = app.environment_menu.closed()
				app.server_monitor = ServerMonitor{
					session: app.server_snapshot.control_path
					reply:   chan host.ServerMetricsReply{cap: 1}
				}
				app.poll_server_monitor()
			}
		}
		'server_metrics_close' { app.server_monitor = ServerMonitor{} }
		'server_metrics_network', 'server_metrics_disk' {
			app.server_monitor.disk_tab = event == 'server_metrics_disk'
		}
		else { return false }
	}
	return true
}

fn (mut app Workshop) poll_server_monitor() {
	if !app.server_monitor_open() { return }
	if !app.can_monitor_server() || app.server_monitor.session != app.server_snapshot.control_path {
		app.server_monitor = ServerMonitor{}
		return
	}
	now := time.ticks()
	if app.server_monitor.pending {
		select {
			reply := <-app.server_monitor.reply {
				app.server_monitor.pending = false
				app.server_monitor.error = reply.error
				if reply.error == '' {
					at := time.now().hhmmss()
					rates := host.server_metrics_rates(app.server_monitor.latest, reply.data)
					app.server_monitor.history << ServerMetricPoint{ at: at, rates: rates }
					if app.server_monitor.history.len > 31 {
						app.server_monitor.history = app.server_monitor.history[1..].clone()
					}
					app.server_monitor.latest = reply.data
					app.server_monitor.last_seen = at
				}
			}
			else {
			}
		}
	}
	if app.server_monitor.pending || now < app.server_monitor.next_sample || app.server_busy || app.server_snapshot.busy {
		return
	}
	select {
		app.server_worker.commands <- host.ServerCommand{
			action:          .metrics
			server:          app.server_snapshot.server
			metrics_session: app.server_monitor.session
			metrics_reply:   app.server_monitor.reply
		} {
			app.server_monitor.pending = true
		}
		else {
		}
	}
	app.server_monitor.next_sample = now + 2000
}

fn metric_bytes(bytes f64) string {
	if bytes < 1024 { return '${bytes:.0f} B' }
	mut value := bytes / 1024
	for unit in ['KiB', 'MiB', 'GiB', 'TiB'] {
		if value < 1024 || unit == 'TiB' { return '${value:.1f} ${unit}' }
		value /= 1024
	}
	return ''
}

fn metric_percent(total u64, used u64) f64 {
	return if total > 0 { 100 * f64(used) / f64(total) } else { 0.0 }
}

fn server_metric_card(id string, title string, value string, detail string, percent f64, known bool, frame ui2.Rect) ui2.Element {
	mut children := [
		label(id + '_title', title, 10, 6, frame.width - 20, 13, workbench_colors.ink),
		label(id + '_value', if known { value } else { '—' }, 10, 31, frame.width - 20, 22, workbench_colors.ink),
		label(id + '_detail', detail, 10, 82, frame.width - 20, 11, workbench_colors.muted),
	]
	if known {
		if bar := ui2.linear_progress(ui2.LinearProgressConfig{
			id:    id + '_progress'
			frame: ui2.rect(10, 68, frame.width - 20, 8)
			value: percent
			theme: workbench_component_theme
		}) {
			children << bar
		}
	}
	return ui2.view(id, frame, ui2.BoxStyle{ bg: workbench_colors.sidebar, radius: 8 }, children)
}

fn metric_rate_text(known bool, rate f64) string {
	return if known { monitoring_format(rate) } else { '—' }
}

fn monitoring_format(value f64) string {
	return metric_bytes(value) + '/s'
}

fn server_metrics_plot(id string) bool {
	return id in ['server_metrics_io_chart', 'server_metrics_net_chart']
}

fn server_metrics_axis_unit(peak f64) (f64, string) {
	mut scale := 1.0
	for unit in ['B/s', 'KiB/s', 'MiB/s', 'GiB/s', 'TiB/s'] {
		if peak / scale < 1024 || unit == 'TiB/s' { return scale, unit }
		scale *= 1024
	}
	return 1, 'B/s'
}

fn server_monitor_view(app &Workshop, bounds ui2.Rect) !ui2.Element {
	width := connection_dialog_width(bounds) - 48
	monitor := app.server_monitor
	sample := monitor.latest
	rates := if monitor.history.len > 0 {
		monitor.history.last().rates
	} else {
		host.ServerMetricsRates{}
	}
	has_load := sample.load.len == 3 && sample.cores > 0
	load := if has_load { sample.load[0] } else { 0.0 }
	mem_known := sample.memory_known && sample.memory_total > 0 && sample.memory_available <= sample.memory_total
	mem := if mem_known { sample.memory_total - sample.memory_available } else { u64(0) }
	mem_pc := metric_percent(sample.memory_total, mem)
	space_pc := metric_percent(sample.space_total, sample.space_used)
	updated := if monitor.last_seen != '' {
		ui_text('更新 ') + monitor.last_seen
	} else {
		ui_text('等待服务器采样…')
	}
	mut rows := [label('server_metrics_updated', updated, 0, 0, width, 12, workbench_colors.muted)]
	columns := if width >= 500 { 4 } else { 2 }
	cell := (width - f64(columns - 1) * 10) / f64(columns)
	titles := ['系统负载', 'CPU 占用', '内存占用', '磁盘占用 /']
	values := ['${load:.2f}', '${rates.cpu:.1f}%', '${mem_pc:.1f}%', '${space_pc:.1f}%']
	details := [
		if has_load {
			'5m ${sample.load[1]:.2f} · 15m ${sample.load[2]:.2f}'
		} else {
			ui_text('1 / 5 / 15 分钟')
		},
		if sample.cores > 0 { ui_text('${sample.cores} 个逻辑核心') } else { '' },
		if mem_known {
			'${metric_bytes(f64(mem))} / ${metric_bytes(f64(sample.memory_total))}'
		} else {
			''
		},
		if sample.space_known {
			'${metric_bytes(f64(sample.space_used))} / ${metric_bytes(f64(sample.space_total))}'
		} else {
			''
		},
	]
	percents := [if has_load { load / f64(sample.cores) * 100 } else { 0.0 }, rates.cpu, mem_pc,
		space_pc]
	known := [has_load, rates.cpu_known, mem_known, sample.space_known]
	for i, title in titles {
		rows << server_metric_card('server_metrics_card_${i}', title, values[i], details[i], percents[i], known[i],
			ui2.rect(f64(i % columns) * (cell + 10), 38 + f64(i / columns) * 130, cell, 120))
	}
	tabs_y := 40.0 + f64(4 / columns) * 130
	tabs := [
		ui2.TabBarItem{ id: 'network', label: ui_text('流量'), action_id: 'server_metrics_network' },
		ui2.TabBarItem{ id: 'disk', label: ui_text('磁盘 I/O'), action_id: 'server_metrics_disk' },
	]
	if bar := workbench_pill_tabs('server_metrics_tabs', ui_text('监控'), tabs,
		if monitor.disk_tab { 'disk' } else { 'network' }, width, tabs_y) {
		rows << bar
	}
	y := tabs_y + 54
	if monitor.disk_tab {
		rows << label('server_io_read', ui_text('读取 ') + metric_rate_text(rates.io.known, rates.io.read), 0, y, width / 2, 13, workbench_colors.ink)
		rows << label('server_io_write', ui_text('写入 ') + metric_rate_text(rates.io.known, rates.io.write), width / 2, y, width / 2, 13, workbench_colors.ink)
		iops := if rates.operations_known { '${rates.operations:.1f} IOPS' } else { '—' }
		latency := if rates.latency_known { '${rates.latency:.1f} ms' } else { '—' }
		rows << label('server_io_ops', ui_text('读写次数 ') + iops, 0, y + 27, width / 2, 11, workbench_colors.muted)
		rows << label('server_io_latency', ui_text('平均延迟 ') + latency, width / 2, y + 27, width / 2, 11, workbench_colors.muted)
	} else {
		rows << label('server_net_tx', ui_text('上行 ') + metric_rate_text(rates.net.known, rates.net.write), 0, y, width / 2, 13, workbench_colors.ink)
		rows << label('server_net_rx', ui_text('下行 ') + metric_rate_text(rates.net.known, rates.net.read), width / 2, y, width / 2, 13, workbench_colors.ink)
		rows << label('server_net_sent', ui_text('累计发送 ') + if sample.net_known {
			metric_bytes(f64(sample.net_write))
		} else {
			'—'
		}, 0, y + 27, width / 2, 11, workbench_colors.muted)
		rows << label('server_net_received', ui_text('累计接收 ') + if sample.net_known {
			metric_bytes(f64(sample.net_read))
		} else {
			'—'
		}, width / 2, y + 27, width / 2, 11, workbench_colors.muted)
	}
	rows << ui2.view('server_metrics_chart', ui2.rect(0, y + 66, width, 190),
		ui2.BoxStyle{ transparent: true }, [server_monitor_chart(monitor, width)])
	return connection_dialog(server_metrics_modal_id, 'server_metrics_close',
		ui_text('服务器状态') + ' · ' + app.server_snapshot.server.name, bounds, rows, '关闭')
}

fn server_monitor_chart(monitor ServerMonitor, width f64) ui2.Element {
	if monitor.error != '' {
		return state_notice('server_metrics_error', '采样未完成', monitor.error, ui2.rect(0, 0, width, 70), 'warning')
	}
	mut first := []f64{}
	mut second := []f64{}
	mut peak := 0.0
	for point in monitor.history {
		r := if monitor.disk_tab { point.rates.io } else { point.rates.net }
		if r.known { peak = math.max(peak, math.max(r.read, r.write)) }
		first << if r.known {
			if monitor.disk_tab { r.read } else { r.write }
		} else {
			math.nan()
		}
		second << if r.known {
			if monitor.disk_tab { r.write } else { r.read }
		} else {
			math.nan()
		}
	}
	if first.any(!math.is_nan(it)) {
		scale, unit := server_metrics_axis_unit(peak)
		title_a := ui_text(if monitor.disk_tab { '读取' } else { '上行' })
		title_b := ui_text(if monitor.disk_tab { '写入' } else { '下行' })
		if chart := ui2.line_chart(ui2.LineChartConfig{
			id:                  if monitor.disk_tab {
				'server_metrics_io_chart'
			} else {
				'server_metrics_net_chart'
			}
			frame:               ui2.rect(0, 0, width, 190)
			categories:          monitor.history.map(it.at)
			series:              [
				ui2.PlotSeries{ key: 'first', name: title_a, values: first.map(it / scale), color: workbench_colors.accent },
				ui2.PlotSeries{ key: 'second', name: title_b, values: second.map(it / scale), color: workbench_colors.green },
			]
			theme:               workbench_component_theme
			curve:               .linear
			x_tick_count:        3
			y_tick_count:        4
			margin:              ui2.PlotMargin{top: 23}
			y_min:               0.0
			interactive:         false
			reduce_motion:       true
			dots:                true
			accessibility_label: title_a + ' / ' + title_b
		}) {
			mut children := chart.children.clone()
			children << ui2.label(chart.id + '_unit', unit, ui2.rect(4, 2, width - 8, 16),
				ui2.TextStyle{size: 11, color: workbench_colors.muted, lines: 1})
			return ui2.Element{...chart, children: children}
		}
	}
	return label('server_metrics_waiting', if monitor.history.len < 2 {
		'正在采样，速率将在下一次采样后显示。'
	} else {
		'当前无法读取此项速率。'
	},
		0, 0, width, 12, workbench_colors.muted)
}
