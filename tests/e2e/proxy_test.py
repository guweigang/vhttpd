"""Run with VHTTPD_BIN=/path/to/vhttpd python3 tests/e2e/proxy_test.py."""
import http.client
import http.server
import os
from pathlib import Path
import socket
import ssl
import subprocess
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[2]


first_event = b': ready\r\nid: 8\r\nretry: 3000\r\ndata: first\r\n\r\n'
last_event = 'event: token\ndata: 中文\ndata: [DONE]\n\ndata: more\n\n'.encode()
first_upload = threading.Event()
upload_closed = threading.Event()
release = threading.Event()
disconnected = threading.Event()
download_closed = threading.Event()
block_size = 65536
blocks = max(1025, int(os.environ.get("VHTTPD_DOWNLOAD_MIB", "64")) * 16)
upload_blocks = max(1025, int(os.environ.get("VHTTPD_UPLOAD_MIB", "64")) * 16)
upload_size = upload_blocks * block_size
range_start = (blocks - 1) * block_size
file_size = blocks * block_size
binary_block = bytes(range(256)) * 256


def file_block(i):
    return i.to_bytes(4, 'big') + binary_block[4:]


def upload_block(i):
    data = file_block(i)
    if i == 0:
        prefix = b'--xyz\r\nContent-Disposition: form-data; name="file"; filename="data.bin"\r\n\r\n'
        return prefix + data[len(prefix):]
    if i == upload_blocks - 1:
        suffix = b'\r\n--xyz--\r\n'
        return data[:-len(suffix)] + suffix
    return data


large_event = b'data: ' + b'x' * 65528 + b'\n\n'


class Origin(http.server.BaseHTTPRequestHandler):
    def events(self):
        self.send_response(200)
        self.send_header('Content-Type', 'Text/Event-Stream; charset=utf-8')
        self.send_header('X-Resume', self.headers.get('Last-Event-ID', 'none'))
        self.send_header('Connection', 'X-Private, close')
        self.send_header('X-Private', 'strip')
        chunked = self.path != '/fixed'
        if chunked:
            self.send_header('Transfer-Encoding', 'chunked')
        else:
            self.send_header('Content-Length', str(len(first_event) + len(last_event)))
        self.end_headers()

        def send(data):
            if chunked:
                data = b'%x\r\n' % len(data) + data + b'\r\n'
            self.wfile.write(data)
            self.wfile.flush()

        if self.path == '/large':
            for _ in range(1025):
                send(large_event)
        else:
            send(first_event[:4])
            send(first_event[4:])
            if not release.wait(6):
                return
            for byte in last_event:
                send(bytes([byte]))
        if chunked:
            self.wfile.write(b'0\r\n\r\n')

    def do_PUT(self):
        if self.path == '/limit':
            self.rfile.read()
            upload_closed.set()
            return
        chunked = self.path == '/chunk-upload'
        assert self.headers['Content-Type'] == 'multipart/form-data; boundary=xyz'
        assert 'Expect' not in self.headers
        if chunked:
            assert self.headers.get_all('Transfer-Encoding') == ['chunked']
            assert 'Content-Length' not in self.headers
        else:
            assert self.headers.get_all('Content-Length') == [str(upload_size)]
            assert 'Transfer-Encoding' not in self.headers
        for i in range(upload_blocks):
            if chunked:
                assert int(self.rfile.readline(), 16) == block_size
            data = self.rfile.read(block_size)
            if not data:
                upload_closed.set()
                return
            assert data == upload_block(i), (i, len(data))
            if chunked:
                assert self.rfile.read(2) == b'\r\n'
            if i == 0:
                first_upload.set()
        if chunked:
            assert self.rfile.read(5) == b'0\r\n\r\n'
        self.send_response(201)
        self.send_header('Content-Length', '2')
        self.end_headers()
        self.wfile.write(b'ok')

    do_PATCH = do_PUT

    def do_POST(self):
        if self.path == '/upload':
            return self.do_PUT()
        if self.headers.get('Upgrade'):
            self.do_GET()
            return
        body = self.rfile.read(int(self.headers['Content-Length']))
        if self.path == '/fixed' and body == b'prompt':
            return self.events()
        self.send_response(201)
        for key in ['Host', 'X-Forwarded-For', 'X-Forwarded-Proto', 'X-Forwarded-Host',
                    'Forwarded', 'X-Hop']:
            if key in self.headers:
                self.send_header('Echo-' + key, self.headers[key])
        self.send_header('Set-Cookie', 'a=1')
        self.send_header('Set-Cookie', 'b=2')
        self.send_header('Connection', 'X-Secret')
        self.send_header('X-Secret', 'drop')
        self.end_headers()
        self.wfile.write(self.path.encode() + body)

    def do_HEAD(self):
        self.send_response(200)
        self.send_header('Content-Length', str(file_size))
        self.end_headers()

    def download(self):
        partial = self.headers.get('Range') == f'bytes={range_start}-'
        chunked = self.path == '/chunked'
        if chunked:
            # Exercise a response with no fields left after dechunking.
            self.send_response_only(200)
        else:
            self.send_response(206 if partial else 200)
            self.send_header('Content-Type', 'application/octet-stream')
            self.send_header('Accept-Ranges', 'bytes')
            self.send_header('ETag', '"v1"')
        if partial:
            self.send_header('Content-Range', f'bytes {range_start}-{file_size-1}/{file_size}')
            self.send_header('Content-Length', str(block_size))
            self.send_header('Content-Disposition', 'attachment; filename="data.bin"')
        elif chunked:
            self.send_header('Transfer-Encoding', 'chunked')
        else:
            self.send_header('Content-Length', str(file_size))
        self.end_headers()
        try:
            for i in range(blocks - 1 if partial else 0, blocks):
                data = file_block(i)
                self.wfile.write(b'10000\r\n' + data + b'\r\n' if chunked else data)
                if self.path == '/short':
                    return
                if i == 0 and not release.wait(6):
                    return
            if chunked:
                self.wfile.write(b'0\r\n\r\n')
        except (BrokenPipeError, ConnectionResetError):
            if self.path == '/abort':
                download_closed.set()
            else:
                raise

    def do_GET(self):
        if self.path == '/heartbeat':
            self.send_response(200)
            self.send_header('Content-Type', 'text/event-stream')
            self.end_headers()
            try:
                for _ in range(200):
                    self.wfile.write(b': keepalive\n\n')
                    time.sleep(.025)
            except (BrokenPipeError, ConnectionResetError):
                disconnected.set()
            return
        if self.path in ('/download', '/chunked', '/abort', '/short'):
            return self.download()
        if self.path == '/truncated':
            self.send_response(200)
            self.send_header('Content-Type', 'text/event-stream')
            self.send_header('Content-Length', str(len(first_event) + 100))
            self.end_headers()
            self.wfile.write(first_event)
            return
        if self.path in ('/sse', '/large'):
            return self.events()
        protocol = self.headers.get('Upgrade')
        if not protocol:
            self.send_response(307)
            self.send_header('Location', '/redirected')
            self.end_headers()
            return
        if self.path == '/wrong':
            protocol = 'other'
        self.connection.settimeout(4)
        self.connection.sendall(b'HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\n'
                                b'Upgrade: ' + protocol.encode() + b'\r\n\r')
        time.sleep(.03)
        self.connection.sendall(b'\n\x00first')
        if self.path != '/wrong':
            self.connection.sendall(self.rfile.read(6))


def exercise_upload(port, context=None, chunked=False, abort=False, xff=None):
    first_upload.clear()
    upload_closed.clear()
    sock = socket.create_connection(('127.0.0.1', port), timeout=6)
    if context:
        sock = context.wrap_socket(sock, server_hostname='localhost')
    with sock:
        if chunked:
            head = 'PATCH /chunk-upload HTTP/1.1\r\nTransfer-Encoding: chunked'
        elif context:
            head = f'POST /upload HTTP/1.1\r\nContent-Length: {upload_size}'
        else:
            head = f'PUT /upload HTTP/1.1\r\nContent-Length: {upload_size}\r\nExpect: 100-continue'
        if xff is not None:
            head += f"\r\nX-Forwarded-For: {xff}"
        sock.sendall((head + '\r\nHost: demo.test\r\nContent-Type: multipart/form-data; boundary=xyz\r\n\r\n').encode())
        if 'Expect:' in head:
            with sock.makefile('rb') as stream:
                assert stream.readline() == b'HTTP/1.1 100 Continue\r\n'
                assert stream.readline() == b'\r\n'
        for i in range(upload_blocks):
            data = upload_block(i)
            sock.sendall(b'10000;ext=value\r\n' + data + b'\r\n' if chunked else data)
            if i == 0:
                assert first_upload.wait(4), 'upstream did not receive first block during upload'
                if abort:
                    sock.close()
                    assert upload_closed.wait(4)
                    return
        if chunked:
            sock.sendall(b'0\r\nExtra: ignored\r\n\r\n')
        res = http.client.HTTPResponse(sock)
        res.begin()
        assert res.status == 201 and res.read() == b'ok', res.status
        print(f'upload TLS={bool(context)} chunked={chunked} verified {upload_size} bytes', flush=True)


def exercise_limits(port):
    for head, code in [('Content-Length: 4294967296\r\nExpect: 100-continue\r\n\r\n', 413),
                       ('Transfer-Encoding: chunked\r\n\r\n4\r\n1234\r\n5\r\n', 413),
                       ('Transfer-Encoding: chunked\r\n\r\n8000000000000000\r\n', 400),
                       ('Transfer-Encoding: chunked\r\n\r\nzz\r\n', 400)]:
        with socket.create_connection(('127.0.0.1', port), timeout=4) as sock:
            sock.sendall(('PUT /limit HTTP/1.1\r\nHost: demo.test\r\n' + head).encode())
            res = http.client.HTTPResponse(sock)
            res.begin()
            assert res.status == code, (res.status, res.read())


def exercise(port):
    def request(method, target, body=None, headers=None):
        conn = http.client.HTTPConnection('127.0.0.1', port, timeout=4)
        conn.request(method, target, body, headers or {'Host': 'demo.test'})
        return conn, conn.getresponse()

    for _ in range(100):
        try:
            conn, res = request('GET', '/')
            break
        except ConnectionRefusedError:
            time.sleep(.05)
    else:
        raise AssertionError('vhttpd did not start')
    assert res.status == 307 and res.getheader('Location') == '/redirected', res.read()
    conn.close()
    exercise_upload(port)
    exercise_upload(port, chunked=True)
    exercise_upload(port, abort=True)
    exercise_limits(port)
    conn, res = request('GET', '/private', headers={'Host': 'other.test'})
    assert res.status == 404
    conn.close()
    for path in ['/health', '/dispatch?path=/other', '/events/stream']:
        conn, res = request('GET', path)
        assert res.status == 307, (path, res.status)
        conn.close()
    conn, res = request('POST', '/api/a%2Fb?q=1&q=2', b'\x00body', {
        'Host': 'demo.test', 'Connection': 'close, X-Hop', 'X-Hop': 'drop',
        'X-Forwarded-Proto': 'https', 'X-Forwarded-For': 'spoof', 'Forwarded': 'spoof'})
    assert res.status == 201, res.read()
    assert res.read() == b'/api/a%2Fb?q=1&q=2\x00body'
    assert res.headers.get_all('Set-Cookie') == ['a=1', 'b=2'], res.headers
    assert res.headers['Echo-Host'] == res.headers['Echo-X-Forwarded-Host'] == 'demo.test'
    assert res.headers['Echo-X-Forwarded-For'] == '127.0.0.1' and res.headers['Echo-X-Forwarded-Proto'] == 'http'
    assert not {'echo-forwarded', 'echo-x-hop', 'x-secret'} & {k.lower() for k in res.headers}
    conn.close()
    # The upstream cannot finish until the client has received the first event.
    for method, path, body in [('GET', '/sse', None), ('POST', '/fixed', b'prompt')]:
        release.clear()
        try:
            conn, res = request(method, path, body, {'Host': 'demo.test', 'Last-Event-ID': '7'})
            assert res.status == 200 and res.headers['X-Resume'] == '7', res.headers
            assert res.headers['X-Accel-Buffering'] == 'no' and 'X-Private' not in res.headers
            assert res.chunked and 'Content-Length' not in res.headers
            assert res.read(len(first_event)) == first_event
        finally:
            release.set()
        assert res.read() == last_event
        conn.close()
    conn, res = request('GET', '/large')
    assert res.status == 200
    for i in range(1025):
        assert res.read(len(large_event)) == large_event, i
    assert res.read() == b''
    conn.close()
    conn, res = request('GET', '/heartbeat')
    assert res.readline() == b': keepalive\n'
    res.close()
    conn.close()
    assert disconnected.wait(3), 'upstream still sending after SSE client disconnect'
    for path in ['/download', '/chunked']:
        release.clear()
        try:
            conn, res = request('GET', path)
            assert res.status == 200, res.headers
            if path == '/download':
                assert res.headers['ETag'] == '"v1"' and res.headers['Accept-Ranges'] == 'bytes'
            assert res.chunked == (path == '/chunked'), res.headers
            assert res.headers.get('Content-Length') == (None if res.chunked else str(file_size))
            assert res.read(block_size) == file_block(0)
        finally:
            release.set()
        for i in range(1, blocks):
            assert res.read(block_size) == file_block(i), i
        assert res.read() == b''
        conn.close()
        print(f'{path} verified {file_size} bytes', flush=True)
    conn, res = request('HEAD', '/download')
    assert res.status == 200 and res.headers['Content-Length'] == str(file_size), res.headers
    assert res.read() == b''
    conn.close()
    conn, res = request('GET', '/download', headers={'Host': 'demo.test', 'Range': f'bytes={range_start}-'})
    assert res.status == 206 and res.headers['Content-Range'] == f'bytes {range_start}-{file_size-1}/{file_size}'
    assert res.headers['Content-Disposition'] == 'attachment; filename="data.bin"'
    assert res.headers['Content-Length'] == str(block_size) and res.read() == file_block(blocks - 1)
    conn.close()
    release.clear()
    try:
        conn, res = request('GET', '/abort')
        assert res.read(block_size) == file_block(0)
        res.close()
        conn.close()
    finally:
        release.set()
    assert download_closed.wait(3), 'upstream still sending after download cancelled'
    conn, res = request('GET', '/short')
    try:
        res.read()
    except http.client.IncompleteRead as exc:
        assert exc.partial == file_block(0)
    else:
        raise AssertionError('truncated download looked complete')
    conn.close()
    conn, res = request('GET', '/truncated')
    assert res.read(len(first_event)) == first_event
    try:
        res.read()
    except http.client.IncompleteRead:
        pass
    else:
        raise AssertionError('truncated SSE looked complete')
    conn.close()
    for method, protocol, target, status in [
            ('POST', 'unknown', '/', 400), ('GET', 'derp', '/wrong', 502),
            ('POST', 'tailscale-control-protocol', '/ts2021', 101), ('GET', 'websocket', '/ws', 101)]:
        headers = {'Connection': 'keep-alive, Upgrade', 'Upgrade': protocol}
        if protocol == 'websocket':
            headers['Sec-WebSocket-Key'] = 'dGhlIHNhbXBsZSBub25jZQ=='
        with socket.create_connection(('127.0.0.1', port), timeout=4) as sock:
            head = ''.join(f'{key}: {val}\r\n' for key, val in headers.items())
            sock.sendall(f'{method} {target} HTTP/1.1\r\nHost: demo.test\r\n{head}Content-Length: 0\r\n\r\n'.encode())
            with sock.makefile('rb') as stream:
                line = stream.readline()
                assert int(line.split()[1]) == status, line
                if status == 101:
                    while stream.readline() not in (b'\r\n', b''):
                        pass
                    assert stream.read(6) == b'\x00first'
                    sock.sendall(b'\xffhello')
                    assert stream.read(6) == b'\xffhello'
                    assert stream.read(1) == b''


def exercise_tls(binary, config, port, work):
    cert = Path(work) / 'cert.pem'
    key = Path(work) / 'key.pem'
    subprocess.run(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1',
                    '-subj', '/CN=localhost', '-addext', 'subjectAltName=DNS:localhost', '-keyout', key, '-out', cert],
                   check=True, stderr=subprocess.PIPE)
    config.write_text(config.read_text() + f'\n[listeners.web.tls]\nenabled = true\ncert = "{cert}"\ncert_key = "{key}"\n')
    context = ssl.create_default_context(cafile=str(cert))
    proc = subprocess.Popen([binary, '--config', config], cwd=work)
    conn = http.client.HTTPSConnection('localhost', port, timeout=4, context=context)
    try:
        for _ in range(100):
            try:
                conn.connect()
                break
            except ConnectionRefusedError:
                time.sleep(.05)
        release.clear()
        conn.request('GET', '/sse', headers={'Host': 'demo.test', 'Accept': 'text/event-stream'})
        res = conn.getresponse()
        assert res.status == 200 and res.read(len(first_event)) == first_event
        release.set()
        assert res.read() == last_event
        conn.request('GET', '/download', headers={'Host': 'demo.test', 'Range': f'bytes={range_start}-'})
        res = conn.getresponse()
        assert res.status == 206 and res.read() == file_block(blocks - 1)
        exercise_upload(port, context)
        exercise_upload(port, context, chunked=True)
    finally:
        release.set()
        conn.close()
        proc.terminate()
        proc.wait(timeout=8)


if __name__ == '__main__':
    with tempfile.TemporaryDirectory() as work, http.server.ThreadingHTTPServer(('127.0.0.1', 0), Origin) as origin:
        threading.Thread(target=origin.serve_forever, daemon=True).start()
        with socket.socket() as probe:
            probe.bind(('127.0.0.1', 0))
            port = probe.getsockname()[1]
        config = Path(work) / 'proxy.toml'
        template = (ROOT / 'examples/headscale/vhttpd.toml').read_text()
        template = template.replace('[[pipelines]]', """[policies.limits.tiny]
max_body_bytes = 8

[[pipelines]]
id = "limited"
ingress = "listener:web"
match.paths = ["/limit"]
match.hosts = ["demo.test"]
policies = ["policy:limits/tiny"]
egress = "adapter:headscale"

[[pipelines]]""")
        config.write_text((template + '\nmatch.hosts = ["demo.test"]\n').replace('18443', str(port)).replace('18080', str(origin.server_port)))
        binary = Path(os.environ.get('VHTTPD_BIN', ROOT / 'vhttpd')).resolve()
        proc = subprocess.Popen([binary, '--config', config], cwd=work)
        try:
            exercise(port)
        finally:
            proc.terminate()
            proc.wait(timeout=8)
        exercise_tls(binary, config, port, work)
        origin.shutdown()
        print('HTTP, uploads, downloads, SSE, HTTPS and Upgrade tests passed')
