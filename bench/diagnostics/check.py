"""Exercise all fixture routes and optionally validate structured samples."""
import argparse
import http.client
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import time

from fixture import create, ROUTES


def check(port):
    for path in ROUTES:
        conn = http.client.HTTPConnection('127.0.0.1', port, timeout=5)
        try:
            conn.request('GET', '/' + path, headers={'Authorization': 'fixture-private-value'})
            response = conn.getresponse()
            body = response.read()
            assert response.status == 200 and len(body) == 128, (path, response.status, body[:160])
            if path.endswith('json'):
                assert json.loads(body) == {'v': 'x' * 120}, path
            elif path.endswith('sql'):
                assert int(json.loads(body)['v']) > 0
            else:
                assert body == b'x' * 128, path
        finally:
            conn.close()


def test(binary, repo, every):
    with tempfile.TemporaryDirectory(dir='/tmp') as directory:
        root = Path(directory) / 'case'
        with socket.socket() as sock:
            sock.bind(('127.0.0.1', 0))
            port = sock.getsockname()[1]
        create(root, port, 1, repo)
        env = dict(os.environ, VHTTPD_LOG_LEVEL='warn', VHTTPD_HTTP_PROFILE_EVERY=every)
        with (root / 'log').open('w') as log:
            child = subprocess.Popen([binary, '--config', root / 'server.toml'], env=env,
                                     stdout=log, stderr=log)
            try:
                for _ in range(300):
                    if child.poll() is not None:
                        raise RuntimeError((root / 'log').read_text()[-1500:])
                    try:
                        with socket.create_connection(('127.0.0.1', port), 1):
                            break
                    except OSError:
                        time.sleep(.05)
                check(port)
                if every == '1':
                    # Cross the periodic QuickJS collection boundary on one lane.
                    conn = http.client.HTTPConnection('127.0.0.1', port, timeout=5)
                    try:
                        for _ in range(256):
                            conn.request('GET', '/js-json')
                            response = conn.getresponse()
                            assert response.status == 200 and len(response.read()) == 128
                    finally:
                        conn.close()
            finally:
                if child.poll() is None:
                    child.terminate()
                    try:
                        child.wait(12)
                    except subprocess.TimeoutExpired:
                        child.kill()
                        child.wait()
                        raise
        assert child.returncode == 143, child.returncode
        lines = [line.split('[http.profile] ', 1)[1] for line in (root / 'log').read_text().splitlines()
                 if '[http.profile] ' in line]
        assert 'fixture-private-value' not in ''.join(lines)
        if every == '0':
            assert not lines
            return
        assert len(lines) == len(ROUTES) + 256, len(lines)
        records = list(map(json.loads, lines))
        rows = {r['pipeline']: r for r in records}
        collections = [r['stages_ns'] for r in records if 'vjsx_gc' in r['stages_ns']]
        assert len(collections) == 1, collections
        assert 0 < collections[0]['vjsx_gc'] <= collections[0]['vjsx_finish']
        print('QuickJS GC sample', collections[0]['vjsx_gc'], 'ns')
        for path, adapter in ROUTES.items():
            row = rows[path.replace('.', '-')]
            stages = row['stages_ns']
            assert row['status'] == 200 and row['total_ns'] > 0
            assert all(0 <= t <= row['total_ns'] for t in stages.values()), row
            assert {'request_prepare', 'route_match', 'pipeline_plan'} <= stages.keys(), row
            if adapter in ('php', 'js'):
                assert {'adapter', 'response_event', 'response_render', 'response_prepare'} <= stages.keys(), row
            if adapter == 'php':
                assert {'dispatch', 'worker_select', 'worker_connect', 'worker_encode',
                        'worker_write', 'worker_first_frame', 'worker_decode'} <= stages.keys(), row
            if adapter == 'js':
                assert {'dispatch', 'vjsx_queue', 'vjsx_prepare', 'vjsx_request',
                        'vjsx_handler', 'vjsx_promise', 'vjsx_response', 'vjsx_finish'} <= stages.keys(), row
        print(json.dumps(rows['php-json']))
        print(json.dumps(rows['js-json']))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--port', type=int, default=18097)
    parser.add_argument('--test-binary', type=Path)
    args = parser.parse_args()
    if args.test_binary:
        for every in ('0', '1'):
            test(args.test_binary.resolve(), Path.cwd(), every)
    else:
        check(args.port)
    print('PASS', len(ROUTES), 'routes')
