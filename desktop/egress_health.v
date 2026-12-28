module main

import egress
import time
import ui

fn (mut p ProfileEditor) health_event(id string) {
	v := ui.text(id)
	p.routes.result = ''
	match id {
		'profile_health_primary' {
			if v == '关闭探测' {
				p.health = egress.HealthCheck{}
				return
			}
			if p.health.primary == '' { p.health = egress.HealthCheck{} }
			p.health.primary = v
			if p.health.backup == v { p.health.backup = '' }
		}
		'profile_health_backup' { p.health.backup = if v == '无备用' { '' } else { v } }
		'profile_health_url' { p.health.url = v }
		'profile_health_expected' { p.health.expected = v.int() }
		'profile_health_interval' { p.health.interval_s = v.int() }
		'profile_health_timeout' { p.health.timeout_s = v.int() }
		'profile_health_failures' { p.health.failures = v.int() }
		'profile_health_successes' { p.health.successes = v.int() }
		else {}
	}
}

fn probe_time(at i64) string {
	return if at == 0 { '—' } else { time.unix(at).utc_to_local().hhmmss() }
}

fn probe_summary(tag string, s egress.Endpoint) string {
	state := match s.state {
		'up' { '可用' }
		'down' { '不可用' }
		else { '待确认' }
	}
	code := if s.status > 0 {
		'HTTP ' + s.status.str()
	} else if s.last == 0 {
		'等待首次探测'
	} else {
		'连接失败或超时'
	}
	return tag + ' · ' + state + ' · ' + code + ' · ' + s.ms.str() + ' ms · 连败 ' + s.failures.str() + ' · ' + probe_time(s.last)
}

fn (p ProfileEditor) health_view(mut rows []ui.Element, width f64, top f64, ready bool) f64 {
	mut y := top
	if !p.catalog.health_supported { return y }
	h := p.health
	report := p.catalog.health_report
	configured := p.catalog.health.primary != ''
	dirty := p.routes.encode() != p.catalog.network_rules || h != p.catalog.health
	rows << label('health_title', '健康检查与主备切换', 0, y + 6, width - 108, 16, workbench_colors.ink)
	rows << button('profile_health_refresh', '刷新状态', width - 100, y, 100, false, ready && !dirty && configured)
	y += 46
	if configured {
		active := if report.stale {
			'等待最新探测结果'
		} else if report.active == 'REJECT' {
			'无可用出口，已阻断'
		} else {
			'当前出口 ' + report.active
		}
		rows << label('health_current', active + ' · 切换 ' + report.switches.str() + ' 次 · 最近 ' + probe_time(report.switched_at), 0, y, width, 14, workbench_colors.ink)
		y += 28
		if !report.stale {
			rows << label('health_main', probe_summary('主', report.primary), 0, y, width, 13, workbench_colors.muted)
			y += 26
			if p.catalog.health.backup != '' {
				rows << label('health_standby', probe_summary('备', report.backup), 0, y, width, 13, workbench_colors.muted)
				y += 26
			}
		}
	}
	mut primary := ['关闭探测']
	mut backup := ['无备用']
	for info in p.catalog.profiles {
		primary << info.id
		if info.id != h.primary { backup << info.id }
	}
	col := (width - 12) / 2
	rows << label('health_main_label', '主出口', 0, y, col, 13, workbench_colors.muted)
	rows << label('health_backup_label', '备用出口', col + 12, y, col, 13, workbench_colors.muted)
	y += 24
	rows << form_select('profile_health_primary', if h.primary == '' {
		primary[0]
	} else {
		h.primary
	}, primary, ui.rect(0, y, col, 36), ready)
	rows << form_select('profile_health_backup', if h.backup == '' { backup[0] } else { h.backup }, backup, ui.rect(col + 12, y, col, 36), ready && h.primary != '')
	y += 48
	if h.primary == '' { return y }
	rows << label('health_url_label', '探测地址 · HTTPS GET，须命中主出口，不含查询参数', 0, y, width, 13, workbench_colors.muted)
	y += 24
	rows << input('profile_health_url', h.url, 'https://api.example.org/health', 0, y, width, ready)
	y += 48
	w := (width - 24) / 3
	for i, title in ['预期状态码', '间隔（秒）', '超时（秒）', '故障阈值',
		'恢复阈值'] {
		field := ['expected', 'interval', 'timeout', 'failures', 'successes'][i]
		options := [['200', '204', '401', '403'], ['15', '30', '60', '120', '300'], ['3', '5',
			'8', '10'], ['1', '2', '3', '4', '5'], ['1', '2', '3', '4', '5']][i]
		value := [h.expected, h.interval_s, h.timeout_s, h.failures, h.successes][i].str()
		x := (i % 3) * (w + 12)
		yy := y + (i / 3) * 72
		rows << label('health_label_' + field, title, x, yy, w, 13, workbench_colors.muted)
		rows << form_select('profile_health_' + field, value, options, ui.rect(x, yy + 24, w, 36), ready)
	}
	return y + 150
}
