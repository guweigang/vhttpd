"""Exercise Workbench's stdin protocol and a live VJSX application with dummy secrets."""
import http.client
import json
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time
import uuid

binary = Path(sys.argv[1]).resolve()
app_id = str(uuid.uuid4())


def change(action, name='', engine='@environment', fail=False, **fields):
    request = dict(include_import_status=True, app_id=app_id if engine == 'site' else '',
                   builtin_entry='builtin:acme' if engine == 'acme' else '',
                   change=dict(action='profile_' + action, name=name, **fields))
    result = subprocess.run([binary, '--workbench-application-variables', config, engine],
                            input=json.dumps(request) + '\n', capture_output=True, text=True)
    assert 'test-secret' not in result.stdout + result.stderr
    assert result.returncode == (2 if fail else 0), (action, result.stderr)
    if not fail:
        return json.loads(result.stdout)['catalog']


def check(expected):
    client = http.client.HTTPConnection('127.0.0.1', port, timeout=5)
    try:
        client.request('GET', '/')
        response = client.getresponse()
        assert response.status == 200, response.status
        assert json.loads(response.read()) == {'result': expected, 'denied': True}
    finally:
        client.close()


with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    config = root / 'vhttpd.toml'
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        port = sock.getsockname()[1]
    config.write_text(f'''version = 2
[server]
pid_file = "{root}/server.pid"
[observability]
event_log = "{root}/events.ndjson"
[listeners.web]
protocol = "http"
transport = "tcp"
host = "127.0.0.1"
port = {port}
[engines.site]
kind = "vjsx"
entry = "{root}/app.mts"
thread_count = 1
enable_fs = true
[adapters.site]
kind = "http-handler"
engine = "engine:site"
[[pipelines]]
id = "site"
ingress = "listener:web"
match.paths = ["*"]
egress = "adapter:site"
''')
    (root / 'app.json').write_text(json.dumps(dict(schema_version=1, id=app_id, name='site',
        version='1.0.0', entry=config.name, credentials={'storage': dict(type='aliyun', required=True)})))
    (root / 'app.mts').write_text('''export default function handle(ctx) {
      const c = ctx.runtime.credentials("storage")
      const result = c === undefined ? "missing" :
        c.accessKeySecret === "test-secret-" + c.accessKeyId ? c.accessKeyId : "mixed"
      return ctx.json({result, denied: ctx.runtime.credentials("ali-prod") === undefined &&
        !ctx.runtime.readTextFile(".runtime/credentials/ali-prod.json")}, 200)
    }''')
    profile = dict(type='aliyun', name='Prod', values=dict(accessKeyId='one', accessKeySecret='test-secret-one'))
    change('create', 'ali-prod', profile=profile)
    assert change('list', engine='site')['requirements']['storage']['type'] == 'aliyun'
    proc = subprocess.Popen([binary, '--config', config], cwd=root)
    try:
        deadline = time.monotonic() + 12
        while True:
            try:
                check('missing')
                break
            except ConnectionRefusedError:
                if proc.poll() is not None or time.monotonic() >= deadline:
                    raise
                time.sleep(.1)
        change('bind', 'storage', 'site', value='ali-prod')
        check('one')
        change('delete', 'ali-prod', profile={'type': 'aliyun'}, fail=True)
        profile['values'] = dict(accessKeyId='two', accessKeySecret='test-secret-two')
        change('rotate', 'ali-prod', profile=profile)
        check('two')
        change('unbind', 'storage', 'site')
        check('missing')
    finally:
        proc.terminate()
        proc.wait(timeout=10)
    change('delete', 'ali-prod', profile={'type': 'aliyun'})
    example = Path(__file__).resolve().parents[2] / 'examples/config/acme-dns01-v2.toml'
    config.write_text(example.read_text().replace('../vjsx/hello-handler.mts', 'app.mts'))
    catalog = change('create', 'cf-prod', profile=dict(type='cloudflare', values={'token': 'test-secret'}))
    assert not catalog['requirements'] and not catalog['bindings']
    assert change('list', engine='acme')['bindings']['dns'] == 'cloudflare-prod'
    change('bind', 'acme', expected='cloudflare-prod', value='cf-prod', fail=True)
    change('bind', 'dns', 'acme', expected='cloudflare-prod', value='cf-prod')
    assert 'dns_credentials = "cf-prod"' in config.read_text()
    change('bind', 'dns', 'acme', expected='cloudflare-prod', value='cf-prod', fail=True)
    assert 'acme' in change('list')['usage']['cf-prod'][0]
    change('delete', 'cf-prod', profile={'type': 'cloudflare'}, fail=True)
print('credential profiles OK')
