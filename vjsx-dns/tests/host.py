"""Exercise VJSX module loading and runtime.httpFetch against a loopback acme-dns fixture."""
import http.client
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile
import threading
import time

SDK = Path(__file__).resolve().parents[1]
BIN = Path(os.environ.get('VHTTPD_BIN', SDK.parent / 'vhttpd')).resolve()
VALUE = 'a' * 43


class Handler(BaseHTTPRequestHandler):
    def do_DELETE(self):
        data = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        assert self.path == '/delete'
        assert data == [{'name': '_acme-challenge', 'type': 'TXT', 'value': VALUE}]
        self.server.paths.append(self.path)
        self.send_response(204)
        self.end_headers()

    def do_POST(self):
        data = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        assert self.headers['X-Api-User'] == 'local-user'
        assert self.headers['X-Api-Key'] == 'local-password'
        assert data == {'subdomain': 'local-id', 'txt': VALUE}
        assert self.path in ('/update', '/redirect')
        self.server.paths.append(self.path)
        self.send_response(302 if self.path == '/redirect' else 200)
        if self.path == '/redirect':
            self.send_header('Location', '/unexpected')
        self.end_headers()
        self.wfile.write(json.dumps({'txt': VALUE}).encode())


APP = """
import {createDNS, fromRuntime} from "./index.mts";
import {verifyProviders} from "./tests/providers.mts";
export default async function handle(ctx) {
  if (ctx.path === "/conformance") {
    await verifyProviders();
    return ctx.json({result:"ok"}, 200);
  }
  if (ctx.path === "/delete") {
    const adapter = fromRuntime({
      async httpFetch(req) {
        if (req.method === "GET") return {ok:true, status:200, body:JSON.stringify({
          total:1, items:[{name:"_acme-challenge", type:"TXT", value:"a".repeat(43)}]})};
        return ctx.runtime.httpFetch({...req, url:"http://127.0.0.1:PORT/delete"});
      }
    });
    const dns = createDNS({provider:"spaceship",zone:"example.org",apiKey:"key",apiSecret:"secret"}, adapter);
    await dns.cleanup({provider:"spaceship",zone:"example.org",name:"_acme-challenge.example.org",
      value:"a".repeat(43),created:true});
    return ctx.json({result:"deleted"}, 200);
  }
  const adapter = fromRuntime({
    httpFetch(req) {
      if (req.url !== "https://example.invalid/update") throw Error("bad endpoint");
      return ctx.runtime.httpFetch({...req, url: "http://127.0.0.1:PORT" + ctx.path});
    }
  });
  const dns = createDNS({provider:"acme-dns",zone:"example.org",endpoint:"https://example.invalid",
    username:"local-user",password:"local-password",subdomain:"local-id"}, adapter);
  try {
    const h = await dns.present("_acme-challenge.example.org", "a".repeat(43));
    await dns.cleanup(h);
    return ctx.json({result:h.lifecycle}, 200);
  } catch (e) { return ctx.json({result:String(e)}, 200); }
}
"""


def run(root, port):
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        web = sock.getsockname()[1]
    shutil.copy(SDK / 'index.mts', root)
    for directory in ('core', 'providers'):
        shutil.copytree(SDK / directory, root / directory)
    (root / 'tests').mkdir()
    for source in (SDK / 'tests').glob('*.mts'):
        shutil.copy(source, root / 'tests')
    (root / 'app.mts').write_text(APP.replace('PORT', str(port)))
    (root / 'test.toml').write_text(f'''version = 2
[server]
pid_file = "{root}/server.pid"
[observability]
event_log = "{root}/events.ndjson"
[listeners.web]
protocol = "http"
transport = "tcp"
host = "127.0.0.1"
port = {web}
[engines.dns]
kind = "vjsx"
entry = "{root}/app.mts"
runtime_profile = "node"
thread_count = 1
enable_network = true
[adapters.dns]
kind = "http-handler"
engine = "engine:dns"
[[pipelines]]
id = "dns"
ingress = "listener:web"
match.paths = ["*"]
egress = "adapter:dns"
''')
    proc = subprocess.Popen([BIN, '--config', 'test.toml'], cwd=root)
    try:
        deadline = time.monotonic() + 15
        while True:
            try:
                with socket.create_connection(('127.0.0.1', web), timeout=1):
                    break
            except OSError:
                if proc.poll() is not None or time.monotonic() > deadline:
                    raise
                time.sleep(.1)
        for path, result in [('/conformance', 'ok'), ('/delete', 'deleted'), ('/update', 'rolling'), ('/redirect', 'Error: acme-dns HTTP 302')]:
            client = http.client.HTTPConnection('127.0.0.1', web, timeout=10)
            client.request('GET', path)
            response = client.getresponse()
            body = response.read()
            client.close()
            assert response.status == 200 and json.loads(body)['result'] == result, body
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()


if __name__ == '__main__':
    with ThreadingHTTPServer(('127.0.0.1', 0), Handler) as server, tempfile.TemporaryDirectory() as tmp:
        server.paths = []
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            run(Path(tmp), server.server_port)
            assert server.paths == ['/delete', '/update', '/redirect']
            print('PASS embedded VJSX transport')
        finally:
            server.shutdown()
