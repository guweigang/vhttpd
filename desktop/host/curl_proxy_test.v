module host

import os

fn test_windows_system_proxy_selection_preserves_explicit_environment() {
	url := 'https://api.github.com/repos/guweigang/vhttpd/releases'
	settings := CurlProxySettings{server: '127.0.0.1:7890', bypass: 'localhost;127.*;<local>'}
	assert curl_proxy_options(url, {}, settings) == ['--proxy', '127.0.0.1:7890']
	assert curl_proxy_options(url, {}, CurlProxySettings{}) == []string{}
	for key in ['https_proxy', 'HTTPS_PROXY', 'Https_Proxy', 'all_proxy', 'ALL_PROXY'] {
		assert curl_proxy_options(url, {key: 'http://127.0.0.1:9999'}, settings) == []string{}
		assert curl_proxy_options(url, {key: ''}, settings) == []string{}
	}
	assert curl_proxy_options(url, {}, CurlProxySettings{server: 'http=127.0.0.1:8080;https=127.0.0.1:7890'}) == ['--proxy', '127.0.0.1:7890']
	assert curl_proxy_options(url, {}, CurlProxySettings{server: 'http=127.0.0.1:8080'}) == []string{}
	assert curl_proxy_options(url, {}, CurlProxySettings{server: 'socks=127.0.0.1:1080'}) == ['--proxy', 'socks5h://127.0.0.1:1080']
	assert curl_proxy_options(url, {}, CurlProxySettings{...settings, bypass: '*.github.com'}) == ['--proxy', '']
	assert curl_proxy_options('https://localhost', {}, settings) == ['--proxy', '']
	assert curl_proxy_options('https://intranet', {}, settings) == ['--proxy', '']
	assert curl_proxy_options(url, {'NO_PROXY': ''}, CurlProxySettings{...settings, bypass: '*.github.com'}) == ['--proxy', '127.0.0.1:7890']
}

fn test_windows_curl_loopback_fixture() ! {
	$if windows {
		ca := os.getenv('VHTTPD_CURL_PROXY_TEST_CA')
		if ca == '' { return }
		job := RuntimeJob{}
		response := job.curl('https://desktop-proxy.test/fixture',
			['--fail', '--silent', '--show-error', '--cacert', ca,
			'--connect-timeout', '5', '--max-time', '10'], 12000)!
		assert response == 'proxy-fixture-ok'
		println('PASS real curl HTTPS download through loopback proxy')
	}
}
