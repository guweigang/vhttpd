module transport

import encoding.binary
import strings

const worker_http_binary_magic = 'VHW'

@[params]
pub struct WorkerHttpBinaryOptions {
pub:
	version    int = 1
	keep_alive bool
}

pub struct WorkerHttpBinaryCodec {}

pub fn WorkerHttpBinaryCodec.encode_request(request WorkerRequestPayload, options WorkerHttpBinaryOptions) string {
	mut frame := strings.new_builder(256 + request.body.len)
	frame.write_string(worker_http_binary_magic)
	frame.write_u8(u8(options.version))
	if options.version == 2 {
		frame.write_u8(if options.keep_alive { 1 } else { 0 })
	}
	write_worker_http_string(mut frame, request.id)
	write_worker_http_string(mut frame, request.method)
	write_worker_http_string(mut frame, request.path)
	write_worker_http_string(mut frame, request.scheme)
	write_worker_http_string(mut frame, request.host)
	write_worker_http_string(mut frame, request.port)
	write_worker_http_string(mut frame, request.protocol_version)
	write_worker_http_string(mut frame, request.remote_addr)
	write_worker_http_map(mut frame, request.query)
	write_worker_http_map(mut frame, request.headers)
	write_worker_http_map(mut frame, request.cookies)
	write_worker_http_map(mut frame, request.attributes)
	write_worker_http_map(mut frame, request.server)
	write_worker_http_u32(mut frame, u32(request.uploaded_files.len))
	for filename in request.uploaded_files {
		write_worker_http_string(mut frame, filename)
	}
	frame.write_string(request.body)
	return frame.str()
}

fn write_worker_http_u32(mut frame strings.Builder, value u32) {
	mut encoded := [4]u8{}
	binary.big_endian_put_u32_fixed(mut encoded, value)
	unsafe { frame.write_ptr(&encoded[0], encoded.len) }
}

fn write_worker_http_string(mut frame strings.Builder, value string) {
	write_worker_http_u32(mut frame, u32(value.len))
	frame.write_string(value)
}

fn write_worker_http_map(mut frame strings.Builder, values map[string]string) {
	write_worker_http_u32(mut frame, u32(values.len))
	for key, value in values {
		write_worker_http_string(mut frame, key)
		write_worker_http_string(mut frame, value)
	}
}

pub fn WorkerHttpBinaryCodec.matches(frame []u8) bool {
	return frame.len >= 4 && frame[0] == `V` && frame[1] == `H` && frame[2] == `W`
		&& frame[3] in [u8(1), 2]
}

pub fn WorkerHttpBinaryCodec.decode_response(frame []u8) !WorkerResponse {
	if !WorkerHttpBinaryCodec.matches(frame) {
		return error('invalid binary HTTP worker response version')
	}
	mut reader := WorkerHttpBinaryReader{
		data:   frame
		offset: worker_http_binary_magic.len + 1
	}
	keep_alive := if frame[3] == 2 {
		if reader.offset == frame.len || frame[reader.offset] > 1 {
			return error('invalid binary HTTP worker response flags')
		}
		reader.offset++
		frame[reader.offset - 1] == 1
	} else {
		false
	}
	status := int(reader.read_u32()!)
	id := reader.read_string()!
	count := reader.read_u32()!
	if count > u32((frame.len - reader.offset) / 8) {
		return error('invalid binary HTTP worker header count')
	}
	mut headers := map[string]string{}
	for _ in 0 .. count {
		key := reader.read_string()!
		headers[key] = reader.read_string()!
	}
	return WorkerResponse{
		status:     status
		id:         id
		headers:    headers
		body:       frame[reader.offset..].bytestr()
		keep_alive: keep_alive
	}
}

struct WorkerHttpBinaryReader {
	data []u8
mut:
	offset int
}

fn (mut reader WorkerHttpBinaryReader) read_u32() !u32 {
	if reader.data.len - reader.offset < 4 {
		return error('truncated binary HTTP worker integer')
	}
	value := binary.big_endian_u32_at(reader.data, reader.offset)
	reader.offset += 4
	return value
}

fn (mut reader WorkerHttpBinaryReader) read_string() !string {
	size := reader.read_u32()!
	if size > u32(reader.data.len - reader.offset) {
		return error('truncated binary HTTP worker string')
	}
	start := reader.offset
	reader.offset += int(size)
	return reader.data[start..reader.offset].bytestr()
}
