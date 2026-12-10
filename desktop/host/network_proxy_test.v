module host

import net
import os
import time

fn test_ssh_proxy_route_preserves_openssh_routing_and_bypass() ! {
	report := 'hostname sg-sgp06.altare.global\nport 25151\n'
	proxy := 'http://127.0.0.1:7890'
	executable := "/tmp/Workbench's 100% build"
	route := ssh_proxy_route_from_config(report, 'altare', {'HTTP_PROXY': proxy}, executable)!
	assert route.url == proxy
	assert route.options == ['-o', 'ProxyCommand=' + shell_quote(executable.replace('%', '%%'))
		+ " --ssh-http-connect 'sg-sgp06.altare.global' 25151", '-o', 'ProxyUseFdpass=no',
		'-o', 'NoHostAuthenticationForProxyCommand=no']
	assert route.environment({'SSH_ASKPASS_REQUIRE': 'force'})['VHTTPD_SSH_CONNECT_PROXY'] == proxy
	for routing in ['proxyjump gateway', 'proxycommand ssh gateway -W %h:%p'] {
		direct := ssh_proxy_route_from_config(report + routing + '\n', 'altare', {'HTTP_PROXY': proxy}, executable)!
		assert direct.options.len == 0
	}
	for exceptions in ['.altare.global:25151', 'altare', '*'] {
		direct := ssh_proxy_route_from_config(report, 'altare', {
			'HTTP_PROXY': proxy
			'NO_PROXY':   exceptions
		}, executable)!
		assert direct.options.len == 0
	}
	assert ssh_proxy_setting('127.5.4.3', 25151, {'HTTP_PROXY': proxy})! == ''
	assert proxy_bypassed('192.168.1.10', 22, '192.168.0.0/16')
	assert !proxy_bypassed('sg.altare.global', 22, '.altare.global:25151')
}

fn testsuite_begin() {
	$if !windows {
		if os.args.len == 2 && os.args[1] == '--connect-fixture' {
			run_ssh_http_connect('ssh.fixture.test', 25151) or {
				eprintln(err)
				exit(1)
			}
			exit(0)
		}
	}
}

fn serve_ssh_connect_fixture(mut listener net.TcpListener, requests chan string) {
	listener.set_accept_timeout(4 * time.second)
	mut client := listener.accept() or { return }
	defer { client.close() or {} }
	client.set_read_timeout(4 * time.second)
	mut header := ''
	mut byte := []u8{len: 1}
	for header.len < 4096 && !header.ends_with('\r\n\r\n') {
		if (client.read(mut byte) or { return }) == 0 { return }
		header += byte.bytestr()
	}
	requests <- header
	client.write_string('HTTP/1.1 200 Connection established\r\n\r\nSSH-2.0-fixture\r\n') or { return }
	for _ in 0 .. 4 {
		if (client.read(mut byte) or { return }) == 0 { return }
		client.write(byte) or { return }
	}
}

fn test_ssh_connect_helper_preserves_interactive_data() ! {
	$if !windows {
		mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
		defer { listener.close() or {} }
		port := listener.addr()!.port()!
		requests := chan string{cap: 1}
		peer := spawn serve_ssh_connect_fixture(mut listener, requests)
		defer { peer.wait() }
		mut child := os.new_process(os.executable())
		child.set_args(['--connect-fixture'])
		child.set_environment({'VHTTPD_SSH_CONNECT_PROXY': 'http://127.0.0.1:${port}'})
		child.set_redirect_stdio()
		child.run()
		defer {
			if child.is_alive() { child.signal_kill() }
			child.wait()
			child.close()
		}
		select {
			request := <-requests { assert request.starts_with('CONNECT ssh.fixture.test:25151 HTTP/1.1\r\n') }
			5 * time.second { assert false, 'CONNECT request did not reach the fixture proxy' }
		}
		child.stdin_write('pong')
		mut output := ''
		deadline := time.ticks() + 5000
		for time.ticks() < deadline && !output.ends_with('pong') {
			if child.is_pending(.stdout) { output += child.stdout_read() }
			time.sleep(10 * time.millisecond)
		}
		assert output == 'SSH-2.0-fixture\r\npong'
	}
}
