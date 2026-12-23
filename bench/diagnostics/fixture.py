"""Generate matched loopback HTTP workloads in a fresh directory."""
import argparse
import json
import os
from pathlib import Path

ROUTES = {'fixed': 'fixed', 'asset.txt': 'asset', 'js-text': 'js', 'js-json': 'js',
          'php-text': 'php', 'php-json': 'php', 'php-sql': 'php'}


def create(root, port, workers, repo):
    worker = repo / 'php/package/bin/vphp-worker'
    if not worker.is_file() or not 1 <= workers <= 128 or not 1 <= port <= 65535:
        raise ValueError('Check --repo, --port and --workers')
    root.mkdir(mode=0o700)
    public = root / 'public'
    public.mkdir()
    (public / 'asset.txt').write_bytes(b'x' * 128)
    (root / 'app.js').write_text("""
globalThis.__vhttpd_handle = async ctx => {
  if (ctx.path === '/js-json') return ctx.json({v:'x'.repeat(120)});
  return ctx.text('x'.repeat(128));
};
""")
    (root / 'app.php').write_text("""<?php
return static function(array $request): array {
    $path = parse_url($request['path'], PHP_URL_PATH);
    if ($path === '/php-text') return ['status'=>200, 'body'=>str_repeat('x', 128)];
    $value = str_repeat('x', 120);
    if ($path === '/php-sql') {
        static $db;
        if (!$db) {
            $db = new PDO('sqlite::memory:');
            $db->exec('CREATE TABLE counters (n INTEGER); INSERT INTO counters VALUES (0)');
        }
        $db->exec('UPDATE counters SET n=n+1');
        $value = str_pad((string)$db->query('SELECT n FROM counters')->fetchColumn(), 120, '0', STR_PAD_LEFT);
    }
    return ['status'=>200, 'headers'=>['Content-Type'=>'application/json'],
            'body'=>json_encode(['v'=>$value], JSON_THROW_ON_ERROR)];
};
""")
    quote = lambda p: json.dumps(str(p))
    config = f'''version = 2
[server]
pid_file = {quote(root / "server.pid")}
[observability]
event_log = {quote(root / "events.ndjson")}
[listeners.web]
protocol = "http"
host = "127.0.0.1"
port = {port}
[engines.js]
kind = "vjsx"
entry = {quote(root / "app.js")}
thread_count = {workers}
[engines.php]
kind = "php-worker"
entry = {quote(worker)}
app = {quote(root / "app.php")}
socket = {quote(root / "worker.sock")}
autostart = true
pool_size = {workers}
queue_capacity = 256
queue_timeout_ms = 2000
[adapters.fixed]
kind = "fixed-response"
options.status = "200"
options.body = "{'x' * 128}"
[adapters.asset]
kind = "static"
root = {quote(public)}
[adapters.js]
kind = "http-handler"
engine = "engine:js"
[adapters.php]
kind = "http-handler"
engine = "engine:php"
'''
    for path, adapter in ROUTES.items():
        config += f'''
[[pipelines]]
id = "{path.replace('.', '-')}"
ingress = "listener:web"
match.paths = ["/{path}"]
match.methods = ["GET"]
egress = "adapter:{adapter}"
'''
    (root / 'server.toml').write_text(config)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory', type=Path, help='new directory under /tmp')
    parser.add_argument('--repo', type=Path, default=Path(os.getcwd()))
    parser.add_argument('--workers', type=int, default=7)
    parser.add_argument('--port', type=int, default=18097)
    args = parser.parse_args()
    create(args.directory.resolve(), args.port, args.workers, args.repo.resolve())
