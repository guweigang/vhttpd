module transport

import encoding.hex
import os

fn test_worker_http_binary_v2_matches_php_fixture() {
	path := os.join_path(os.dir(@FILE), '..', '..', '..', 'tests', 'fixtures',
		'worker-http-binary-v2.hex')
	fixture := os.read_lines(path) or { panic(err) }
	request := WorkerRequestPayload{
		id:               'trace'
		method:           'POST'
		path:             '/binary'
		scheme:           'https'
		host:             'example.test'
		port:             '443'
		protocol_version: '1.1'
		remote_addr:      '127.0.0.1'
		query:            {
			'q': 'a'
		}
		headers:          {
			'x-request-id': 'req'
		}
		cookies:          {
			'cookie': 'v'
		}
		attributes:       {
			'key': 'value'
		}
		server:           {
			'method': 'POST'
		}
		uploaded_files:   ['upload.bin']
		body:             'A\x00\xffZ'
	}
	assert WorkerHttpBinaryCodec.encode_request(request, true).bytes().hex() == fixture[0]
	frame := hex.decode(fixture[1]) or { panic(err) }
	response := WorkerHttpBinaryCodec.decode_response(frame) or { panic(err) }
	assert response.id == 'trace'
	assert response.status == 201
	assert response.headers == {
		'content-type': 'application/octet-stream'
	}
	assert response.body == request.body
	assert response.keep_alive
	one_shot := hex.decode('5648570200' + fixture[1][10..]) or { panic(err) }
	one_shot_response := WorkerHttpBinaryCodec.decode_response(one_shot) or { panic(err) }
	assert !one_shot_response.keep_alive
	assert one_shot_response.body == response.body
	invalid_flags := hex.decode('5648570280' + fixture[1][10..]) or { panic(err) }
	if _ := WorkerHttpBinaryCodec.decode_response(invalid_flags) {
		assert false, 'response accepted reserved flags'
	}
	old_version := hex.decode('56485701' + fixture[1][10..]) or { panic(err) }
	assert !WorkerHttpBinaryCodec.matches(old_version)

	for size in 4 .. frame.len - request.body.len {
		if _ := WorkerHttpBinaryCodec.decode_response(frame[..size]) {
			assert false, 'response accepted truncated metadata at ${size}'
		}
	}
}
