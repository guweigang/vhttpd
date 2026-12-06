module host

import json2 as json

pub struct ServerMetrics {
pub:
	uptime           f64
	cores            int
	load             []f64
	cpu_total        u64
	cpu_idle         u64
	memory_known     bool
	memory_total     u64
	memory_available u64
	space_known      bool
	space_total      u64
	space_used       u64
	net_known        bool
	net_devices      []string
	net_read         u64
	net_write        u64
	io_known         bool
	io_devices       []string
	io_read          u64
	io_write         u64
	io_operations    u64
	io_millis        u64
}

pub struct ServerMetricsReply {
pub:
	data  ServerMetrics
	error string
}

pub struct MetricsRate {
pub:
	known bool
	read  f64
	write f64
}

pub struct ServerMetricsRates {
pub:
	cpu_known        bool
	cpu              f64
	net              MetricsRate
	io               MetricsRate
	operations_known bool
	operations       f64
	latency_known    bool
	latency          f64
}

fn metrics_rate(seconds f64, known bool, read u64, write u64, prior_read u64, prior_write u64) MetricsRate {
	if !known || read < prior_read || write < prior_write { return MetricsRate{} }
	return MetricsRate{ known: true, read: f64(read - prior_read) / seconds, write: f64(write - prior_write) / seconds }
}

pub fn server_metrics_rates(previous ServerMetrics, current ServerMetrics) ServerMetricsRates {
	seconds := current.uptime - previous.uptime
	if previous.uptime <= 0 || seconds <= 0 { return ServerMetricsRates{} }
	cpu_known := previous.cores > 0 && previous.cores == current.cores
		&& current.cpu_total > previous.cpu_total && current.cpu_idle >= previous.cpu_idle
		&& current.cpu_idle - previous.cpu_idle <= current.cpu_total - previous.cpu_total
	net := metrics_rate(seconds, previous.net_known && current.net_known && previous.net_devices == current.net_devices,
		current.net_read, current.net_write, previous.net_read, previous.net_write)
	io := metrics_rate(seconds, previous.io_known && current.io_known && previous.io_devices == current.io_devices,
		current.io_read, current.io_write, previous.io_read, previous.io_write)
	operations_known := io.known && current.io_operations >= previous.io_operations
	operations := if operations_known {
		current.io_operations - previous.io_operations
	} else {
		u64(0)
	}
	latency_known := operations > 0 && current.io_millis >= previous.io_millis
	return ServerMetricsRates{
		cpu_known:        cpu_known
		cpu:              if cpu_known {
			100 * (1 - f64(current.cpu_idle - previous.cpu_idle) / f64(current.cpu_total - previous.cpu_total))
		} else {
			0.0
		}
		net:              net
		io:               io
		operations_known: operations_known
		operations:       f64(operations) / seconds
		latency_known:    latency_known
		latency:          if latency_known {
			f64(current.io_millis - previous.io_millis) / f64(operations)
		} else {
			0.0
		}
	}
}

pub fn (state ServerSnapshot) supports_host_metrics() bool {
	return state.connected && state.control_path != '' && state.host_key.id == ''
		&& state.platform in ['linux', 'linux-amd64', 'linux-arm64']
}

fn (s &ServerSession) sample_server_metrics(command ServerCommand) ServerMetricsReply {
	if !s.state.supports_host_metrics() || s.state.control_path != command.metrics_session || command.server != s.server {
		return ServerMetricsReply{ error: '服务器连接已变化。' }
	}
	script := $embed_file('remote_scripts/server_metrics.py').to_string()
	body := s.shell_limited('python3 -c ' + shell_quote(script), 4000, 24576) or {
		return ServerMetricsReply{ error: '服务器状态读取失败，请检查 SSH 连接和远端 Python 3。' }
	}
	sample := json.decode[ServerMetrics](body.trim_space()) or {
		return ServerMetricsReply{ error: '服务器状态响应无法解析。' }
	}
	if sample.uptime <= 0 || sample.load.len != 3 || sample.cores < 1 || sample.cpu_total == 0 {
		return ServerMetricsReply{ error: '服务器状态响应不完整。' }
	}
	return ServerMetricsReply{ data: sample }
}
