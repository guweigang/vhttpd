module main

import host
import ui2

fn test_server_status_requires_current_session_and_stops_sampling_when_closed() ! {
	server := host.RemoteServer{ id: 'server', name: 'Fixture', ssh_host: 'linux.example' }
	mut app := Workshop{
		show_remote:    true
		show_servers:   true
		server_worker:  host.ServerWorker{}
		remote_servers: [server]
	}
	app.load_server_form(server)
	assert !server_detail_view(&app, 340).any(it.id == 'server_metrics_open_container')
	app.server_snapshot = host.ServerSnapshot{
		server_id:    server.id
		server:       server
		connected:    true
		control_path: '/tmp/fixture'
	}
	for platform in ['', 'macos-arm64', 'windows-amd64'] {
		app.server_snapshot = host.ServerSnapshot{ ...app.server_snapshot, platform: platform }
		rows := server_detail_view(&app, 340)
		assert !rows.any(it.id == 'server_metrics_open_container')
		$if macos {
			terminal := rows.filter(it.id == 'server_terminal_open_container')[0]
			assert terminal.frame.x + terminal.frame.width == 340
		}
		assert app.handle_server_monitor_event('server_metrics_open')
		assert !app.server_monitor_open()
		select {
			_ := <-app.server_worker.commands { assert false }
			else {}
		}
	}
	for platform in ['linux-amd64', 'linux-arm64'] {
		app.server_snapshot = host.ServerSnapshot{ ...app.server_snapshot, platform: platform }
		assert server_detail_view(&app, 340).any(it.id == 'server_metrics_open_container')
	}
	assert menu_button_enabled(ui2.screen(workbench_colors.paper, server_detail_view(&app, 340)), 'server_metrics_open')
	assert app.handle_server_monitor_event('server_metrics_open')
	command := <-app.server_worker.commands
	assert command.action == .metrics && command.metrics_session == '/tmp/fixture'
	for disk in [false, true] {
		app.server_monitor.disk_tab = disk
		app.server_monitor.history = [ServerMetricPoint{ at: '23:45:00' }, ServerMetricPoint{
			at:    '23:45:02'
			rates: host.ServerMetricsRates{
				net: host.MetricsRate{ known: true, read: 40 }
				io:  host.MetricsRate{ known: true, write: 12 }
			}
		}]
		for width in [620.0, 980.0] {
			root := ui2.screen(workbench_colors.paper, [server_monitor_view(&app, ui2.rect(0, 0, width, 680))!])
			ui2.validate_element_tree(root)!
			assert all_focus_targets(root).any(it.id == 'server_metrics_close')
			chart_id := if disk { 'server_metrics_io_chart' } else { 'server_metrics_net_chart' }
			assert server_monitor_chart(app.server_monitor, 500).id == chart_id
		}
	}
	assert app.handle_server_monitor_event('server_metrics_close')
	command.metrics_reply <- host.ServerMetricsReply{}
	app.poll_server_monitor()
	assert !app.server_monitor_open() && app.server_monitor.history.len == 0
	select {
		_ := <-app.server_worker.commands {
			assert false
		}
		else {
		}
	}
}

fn test_server_metric_rates_use_elapsed_time_and_reject_counter_resets() {
	previous := host.ServerMetrics{
		uptime:        10
		cores:         2
		cpu_total:     100
		cpu_idle:      80
		net_known:     true
		net_devices:   ['eth0']
		net_read:      20
		net_write:     30
		io_known:      true
		io_devices:    ['vda']
		io_read:       30
		io_write:      50
		io_operations: 10
		io_millis:     40
	}
	current := host.ServerMetrics{
		...previous
		uptime:        12
		cpu_total:     140
		cpu_idle:      110
		net_read:      50
		net_write:     90
		io_read:       50
		io_write:      90
		io_operations: 14
		io_millis:     52
	}
	rates := host.server_metrics_rates(previous, current)
	assert rates.cpu_known && rates.cpu == 25
	assert rates.net.read == 15 && rates.net.write == 30
	assert rates.io.read == 10 && rates.io.write == 20
	assert rates.operations_known && rates.operations == 2
	assert rates.latency_known && rates.latency == 3
	reset := host.server_metrics_rates(previous, host.ServerMetrics{ ...current, net_read: 1, io_devices: ['vdb'] })
	assert !reset.net.known && !reset.io.known
	assert !host.server_metrics_rates(previous, host.ServerMetrics{ ...current, uptime: 1 }).cpu_known
}

fn test_monitor_chart_keeps_ui2_label_geometry_and_one_rate_unit() ! {
	previous_language := workbench_language
	defer { workbench_language = previous_language }
	for language in ['zh-CN', 'en'] {
		workbench_language = language
		for disk in [false, true] {
			monitor := ServerMonitor{disk_tab: disk, history: [ServerMetricPoint{
				at: '22:28:54'
				rates: host.ServerMetricsRates{net: host.MetricsRate{known: true, read: 720}, io: host.MetricsRate{known: true, read: 720}}
			}, ServerMetricPoint{
				at: '22:29:54'
				rates: host.ServerMetricsRates{net: host.MetricsRate{known: true, read: 4100}, io: host.MetricsRate{known: true, read: 4100}}
			}]}
			chart := server_monitor_chart(monitor, 360)
			laid_out := workbench_text_layout(workbench_font_layout(chart))
			ui2.validate_element_tree(laid_out)!
			assert laid_out.children.last().text == 'KiB/s'
			assert chart_label_signature(laid_out) == chart_label_signature(chart)
			assert chart_label_signature(laid_out).any(it.starts_with('22:28:54|'))
		}
	}
}

fn chart_label_signature(element ui2.Element) []string {
	mut signature := []string{}
	if element.kind == .label {
		assert !element.text.contains('\n')
		signature << '${element.text}|${element.text_style.size}|${element.frame.height}'
	}
	for child in element.children { signature << chart_label_signature(child) }
	return signature
}

fn test_shared_modal_visually_separates_surface_from_background() ! {
	previous_mode := workbench_appearance_mode
	defer {
		workbench_appearance_mode = previous_mode
		apply_workbench_appearance()
	}
	for mode in [ui2.ComponentThemeMode.light, .dark] {
		workbench_appearance_mode = mode
		apply_workbench_appearance()
		modal := connection_dialog('fixture', 'close', 'Dialog', ui2.rect(0, 0, 800, 680),
			[label('fixture_body_text', 'Server status', 0, 0, 200, 12, workbench_colors.ink)])!
		ui2.validate_element_tree(ui2.screen(workbench_colors.paper, [modal]))!
		assert modal.children[0].box.opacity == if mode == .dark { 0.62 } else { 0.44 }
		surface := modal.children[1].box
		assert surface.opacity == 1 && surface.bg == workbench_colors.paper
		assert surface.border_top == 1 && surface.border_bottom == 1 && surface.shadow.opacity > 0
	}
}
