"""Exercise local proxy backpressure and sample the server during steady load."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import http.client
import http.server
import json
import math
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[1]
SMALL = b'vhttpd' * 512
LARGE = b'x' * (1536 * 1024)
MEDIUM = LARGE[:768 * 1024]
HOLDING = threading.Event()
RELEASE = threading.Event()


class Origin(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    lock = threading.Lock()
    connections = 0

    def setup(self):
        super().setup()
        with Origin.lock:
            Origin.connections += 1

    def finish(self):
        try:
            super().finish()
        finally:
            with Origin.lock:
                Origin.connections -= 1

    def handle(self):
        try:
            super().handle()
        except ConnectionResetError:
            # Rejected upstream bodies can leave unread bytes at the proxy.
            if getattr(self, 'path', '') not in ('/buffer', '/medium'):
                raise

    def log_message(self, *args):
        pass

    def do_GET(self):
        body = SMALL if self.path == '/small' else LARGE
        if self.path in ('/hold', '/medium'):
            body = MEDIUM
        self.send_response(404 if self.path in ('/buffer', '/hold', '/medium') else 200)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        try:
            if self.path == '/hold':
                self.wfile.write(body[:-1])
                self.wfile.flush()
                HOLDING.set()
                RELEASE.wait(4)
                body = body[-1:]
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            self.close_connection = True


def fetch(port, path):
    client = http.client.HTTPConnection('127.0.0.1', port, timeout=5)
    try:
        client.request('GET', path)
        response = client.getresponse()
        return response.status, response.read()
    finally:
        client.close()


def resources(pid):
    proc = Path('/proc') / str(pid)
    if sys.platform == 'linux':
        fds = len(list((proc / 'fd').iterdir()))
        threads = len(list((proc / 'task').iterdir()))
    else:
        fields = subprocess.check_output(['lsof', '-nP', '-p', str(pid), '-Ff'], text=True)
        fds = sum(row.startswith('f') and row[1:].isdigit() for row in fields.splitlines())
        lines = subprocess.check_output(['ps', '-M', '-p', str(pid)], text=True).splitlines()
        threads = len(lines) - 1
    rss = subprocess.check_output(['ps', '-p', str(pid), '-o', 'rss='], text=True)
    with Origin.lock:
        return dict(rss_kib=int(rss), fds=fds, threads=threads, origin_tcp=Origin.connections)


def exercise(server, port, args):
    for _ in range(100):
        if server.poll() is not None:
            raise RuntimeError('vhttpd exited before readiness')
        try:
            if fetch(port, '/small') == (200, SMALL):
                break
        except OSError:
            pass
        time.sleep(.1)
    else:
        raise RuntimeError('proxy not ready')

    # The 1 MiB test budget must reject large buffered error bodies, allow
    # streaming, and be reusable after every partial upstream response.
    for _ in range(3):
        status, body = fetch(port, '/buffer')
        if status != 503 or len(body) > 1024:
            raise RuntimeError(f'budget rejection: status={status}, size={len(body)}')
        if fetch(port, '/stream') != (200, LARGE) or fetch(port, '/small') != (200, SMALL):
            raise RuntimeError('stream or recovery failed')
    # Both bodies fit individually. While the first response is missing its
    # last byte, the two together must exceed the instance-wide allowance.
    with ThreadPoolExecutor(max_workers=1) as pool:
        held = pool.submit(fetch, port, '/hold')
        try:
            if not HOLDING.wait(3):
                raise RuntimeError('origin never started held response')
            if fetch(port, '/medium')[0] != 503:
                raise RuntimeError('concurrent response bypassed the shared budget')
        finally:
            RELEASE.set()
        if held.result() != (404, MEDIUM) or fetch(port, '/medium') != (404, MEDIUM):
            raise RuntimeError('concurrent response capacity was not restored')
    print(json.dumps(dict(phase='ready', **resources(server.pid))), flush=True)
    stop = threading.Event()
    lock = threading.Lock()
    latencies = []
    failures = total = 0

    def load():
        nonlocal failures, total
        while not stop.is_set():
            start = time.monotonic()
            try:
                ok = fetch(port, '/small') == (200, SMALL)
            except (OSError, http.client.HTTPException):
                ok = False
            elapsed = time.monotonic() - start
            with lock:
                failures += int(not ok)
                total += 1
                latencies.append(elapsed * 1000)
            stop.wait(max(0, args.clients / args.rate - elapsed))

    jobs = [threading.Thread(target=load) for _ in range(args.clients)]
    start = time.monotonic()
    for job in jobs:
        job.start()
    try:
        while (left := start + args.seconds - time.monotonic()) > 0:
            time.sleep(min(left, args.interval))
            with lock:
                sample, latencies = latencies, []
                counts = dict(requests=total, failures=failures)
            sample.sort()
            p99 = round(sample[math.ceil(len(sample) * .99) - 1], 3) if sample else None
            print(json.dumps(dict(phase='load', seconds=round(time.monotonic() - start, 2),
                                  p99_ms=p99, **counts, **resources(server.pid))), flush=True)
    finally:
        stop.set()
        for job in jobs:
            job.join()
    for delay in (1, args.cooldown - 1):
        if delay > 0:
            time.sleep(delay)
            print(json.dumps(dict(phase='idle', seconds=round(time.monotonic() - start, 2),
                                  requests=total, failures=failures, **resources(server.pid))), flush=True)
    if failures or not total:
        raise RuntimeError('steady load failed')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--binary', type=Path, default=ROOT / 'vhttpd')
    for name, default in [('seconds', 60), ('interval', 5), ('clients', 4), ('rate', 100), ('cooldown', 35)]:
        parser.add_argument('--' + name, type=int, default=default)
    args = parser.parse_args()
    if min(args.seconds, args.interval, args.clients, args.rate, args.cooldown) < 1:
        parser.error('duration, interval, clients and rate must be positive')
    with tempfile.TemporaryDirectory() as work, http.server.ThreadingHTTPServer(('127.0.0.1', 0), Origin) as origin:
        threading.Thread(target=origin.serve_forever, daemon=True).start()
        with socket.socket() as probe:
            probe.bind(('127.0.0.1', 0))
            port = probe.getsockname()[1]
        template = (ROOT / 'examples/headscale/vhttpd.toml').read_text()
        config = Path(work) / 'soak.toml'
        config.write_text(template.replace('18443', str(port)).replace('18080', str(origin.server_port)))
        server = subprocess.Popen([args.binary.resolve(), '--config', config], cwd=work,
                                  env=dict(os.environ, VHTTPD_PROXY_BUFFER_MIB='1'),
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            exercise(server, port, args)
        finally:
            if server.poll() is None:
                server.terminate()
            try:
                server.wait(timeout=10)
            except subprocess.TimeoutExpired:
                server.kill()
                server.wait()
                raise
            finally:
                origin.shutdown()


if __name__ == '__main__':
    main()
