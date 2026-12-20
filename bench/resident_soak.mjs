// macOS and Linux loopback soak. See bench/README.md for prerequisites.
import assert from 'node:assert/strict';
import {spawn, execFileSync} from 'node:child_process';
import {randomBytes} from 'node:crypto';
import {once} from 'node:events';
import fs from 'node:fs';
import net from 'node:net';
import path from 'node:path';
import {setTimeout as sleep} from 'node:timers/promises';
import {fileURLToPath} from 'node:url';

const root = fileURLToPath(new URL('../', import.meta.url));
const bin = path.resolve(process.env.VHTTPD_BIN || path.join(root, 'vhttpd'));
const duration = Number(process.argv[2] || 120);
assert(Number.isInteger(duration) && duration >= 1);
assert(['darwin', 'linux'].includes(process.platform));
assert.equal(typeof WebSocket, 'function');
execFileSync('php', ['-r', 'exit(extension_loaded("pdo_sqlite") ? 0 : 1);']);
const dir = fs.mkdtempSync('/tmp/vh-mix-');
const token = randomBytes(18).toString('hex');
const host = '127.0.0.1';
const report = data => console.log(JSON.stringify({at: new Date().toISOString(), ...data}));
const ports = new Set();
while (ports.size < 2) {
  const probe = net.createServer().listen(0, host);
  await once(probe, 'listening');
  ports.add(probe.address().port);
  await new Promise(resolve => probe.close(resolve));
}
const [web, admin] = ports;
const config = path.join(dir, 'server.toml');
fs.writeFileSync(path.join(dir, 'handler.js'), `
globalThis.__vhttpd_handle = async ctx => {
  const rows = Array.from({length:64}, (_,n) => ({n, path:ctx.path}));
  await Promise.resolve();
  return ctx.text(String(rows.length));
};
globalThis.__vhttpd_websocket_handle = frame => ({
  accepted: true,
  commands: frame.event === "message" ? [
    {event:"send", targetId:frame.id, opcode:"text", data:frame.dataText("")}
  ] : []
});
`);
fs.writeFileSync(path.join(dir, 'app.php'), `<?php
return static function(array $request): array {
    static $db;
    $db ??= new PDO('sqlite::memory:');
    $db->exec('CREATE TABLE IF NOT EXISTS counters (id INTEGER PRIMARY KEY, n INTEGER)');
    $db->exec('INSERT INTO counters VALUES (1, 1) ON CONFLICT(id) DO UPDATE SET n=n+1');
    return ['status'=>200, 'body'=>'sql-'.$db->query('SELECT n FROM counters')->fetchColumn()];
};
`);
fs.writeFileSync(config, `version = 2
[server]
pid_file = "${dir}/server.pid"
[observability]
event_log = "${dir}/events.ndjson"
[control]
listener = "listener:admin"
internal_socket = "${dir}/admin.sock"
token = "${token}"
[listeners.admin]
protocol = "http"
host = "${host}"
port = ${admin}
[listeners.web]
protocol = "http"
host = "${host}"
port = ${web}
[engines.js]
kind = "vjsx"
entry = "${dir}/handler.js"
thread_count = 2
websocket_dispatch = true
[engines.sql]
kind = "php-worker"
entry = "${root}php/package/bin/vphp-worker"
app = "${dir}/app.php"
socket = "${dir}/php.sock"
autostart = true
pool_size = 1
queue_capacity = 16
queue_timeout_ms = 2000
[adapters.js]
kind = "http-handler"
engine = "engine:js"
[adapters.sql]
kind = "http-handler"
engine = "engine:sql"
[[pipelines]]
id = "js"
ingress = "listener:web"
match.paths = ["/http","/ws"]
egress = "adapter:js"
[[pipelines]]
id = "sql"
ingress = "listener:web"
match.paths = ["/sql"]
egress = "adapter:sql"
`);
fs.accessSync(bin, fs.constants.X_OK);
const child = spawn(bin, ['--config', config], {
  cwd: root, stdio: ['ignore','pipe','pipe'],
  env: {...process.env, VHTTPD_LOG_LEVEL: 'warn'}
});
let tail = '';
for (const stream of [child.stdout, child.stderr]) {
  stream.on('data', chunk => { tail = (tail + chunk).slice(-3000); });
}
const exited = once(child, 'exit');
const workerPids = new Set();
let stopping = false;
for (const signal of ['SIGINT','SIGTERM']) process.on(signal, () => { stopping = true; });
const counts = {http:0, sql:0, echo:0, connects:0};
async function request(route, control = false) {
  const res = await fetch(`http://${host}:${control ? admin : web}${route}`, {
    headers: control ? {'x-vhttpd-admin-token':token,connection:'close'} : {connection:'close'},
    signal: AbortSignal.timeout(5000)
  });
  const body = await res.text();
  assert.equal(res.status, 200, route+' '+res.status+' '+body.slice(0,160));
  return body;
}
function event(ws, name) {
  return once(ws, name, {signal:AbortSignal.timeout(5000)});
}
let ws;
async function connect() {
  if (ws) {
    const closed = event(ws, 'close');
    ws.close();
    await closed;
  }
  ws = new WebSocket(`ws://${host}:${web}/ws`);
  await event(ws, 'open');
  counts.connects++;
}
async function echo() {
  const expected = 'seq-'+counts.echo;
  const response = event(ws, 'message');
  ws.send(expected);
  const [msg] = await response;
  assert.equal(msg.data, expected);
  counts.echo++;
}
const ps = (pid, ...args) => execFileSync('ps', [...args, '-p', String(pid)], {encoding:'utf8'}).trim();
function resources(pid) {
  if (process.platform === 'linux') {
    const proc = `/proc/${pid}`;
    const status = fs.readFileSync(`${proc}/status`, 'utf8');
    const fds = fs.readdirSync(`${proc}/fd`);
    const sockets = new Set();
    for (const fd of fds) {
      try {
        const match = fs.readlinkSync(`${proc}/fd/${fd}`).match(/^socket:\[(\d+)\]$/);
        if (match) sockets.add(match[1]);
      } catch (err) {
        if (err.code !== 'ENOENT') throw err; // Closed since readdir.
      }
    }
    // TCP tables cover the network namespace. Count only this process's sockets.
    let established = 0;
    for (const table of ['tcp', 'tcp6']) {
      const file = `${proc}/net/${table}`;
      if (table === 'tcp6' && !fs.existsSync(file)) continue;
      for (const row of fs.readFileSync(file, 'utf8').trim().split('\n').slice(1)) {
        const fields = row.trim().split(/\s+/);
        if (fields[3] === '01' && sockets.has(fields[9])) established++;
      }
    }
    return {
      rssKiB:Number(status.match(/^VmRSS:\s+(\d+)/m)[1]),
      threads:Number(status.match(/^Threads:\s+(\d+)/m)[1]),
      fds:fds.length,
      established
    };
  }
  const rows = execFileSync('lsof', ['-nP','-a','-p',String(pid),'-FftT'], {encoding:'utf8'}).split('\n');
  return {
    rssKiB:Number(ps(pid, '-o', 'rss=')),
    threads:ps(pid, '-M').split('\n').length-1,
    fds:rows.filter(r => /^f\d+$/.test(r)).length,
    established:rows.filter(r => r === 'TST=ESTABLISHED').length
  };
}
let baseline;
async function sample(elapsed) {
  const {instances} = JSON.parse(await request('/admin/http/executors', true));
  assert.equal(instances.length, 2, 'expected one runtime for each engine');
  const lanes = instances.find(i => i.engine_ids.includes('js'))?.load.vjsx_lanes;
  assert.equal(lanes?.length, 2, JSON.stringify(instances).slice(0,900));
  const stats = resources(child.pid);
  assert(stats.established >= 1 && stats.established <= 8, 'unexpected established socket count');
  const pids = execFileSync('pgrep', ['-P',String(child.pid)], {encoding:'utf8'}).trim().split('\n').map(Number);
  assert.equal(pids.length, 1, 'expected one PHP worker');
  workerPids.add(pids[0]);
  const workers = pids.map(pid => ({pid, ...resources(pid)}));
  const heap = lanes.map(l => l.memory_used_bytes);
  const gc = lanes.map(l => l.gc_runs);
  report({phase:'sample', elapsed, ...counts, ...stats, workers, heap, gc});
  assert(lanes.every(l => !l.failures && !l.rebuilds), JSON.stringify(lanes));
  if (elapsed >= 60 && !baseline) baseline = {stats, workers};
  if (baseline) {
    assert.deepEqual(pids, baseline.workers.map(w => w.pid));
    for (const [i, item] of [stats, ...workers].entries()) {
      const ref = [baseline.stats, ...baseline.workers][i];
      assert(item.rssKiB <= ref.rssKiB + 131072, 'RSS growth exceeded 128 MiB');
      assert(item.fds <= ref.fds + 32, 'FD growth exceeded 32');
      assert(item.threads <= ref.threads + 16, 'thread growth exceeded 16');
    }
  }
}
try {
  report({phase:'starting', pid:child.pid, duration});
  for (let i=0; i<200; i++) {
    try { await request('/admin/http/executors', true); break; }
    catch (err) {
      if (child.exitCode !== null || i === 199) throw err;
      await sleep(100);
    }
  }
  assert.equal(await request('/http'), '64');
  assert.match(await request('/sql'), /^sql-\d+$/);
  await connect();
  const start = performance.now();
  let next = 0;
  let lastSql = 0;
  while (!stopping && performance.now() - start < duration * 1000) {
    if (counts.echo && counts.echo % 256 === 0) await connect();
    const [http, db] = await Promise.all([request('/http'), request('/sql'), echo()]);
    assert.equal(http, '64');
    assert.match(db, /^sql-\d+$/);
    const current = Number(db.slice(4));
    assert(current > lastSql, 'SQLite counter did not advance');
    lastSql = current;
    counts.http++;
    counts.sql++;
    const elapsed = Math.floor((performance.now() - start)/1000);
    if (elapsed >= next) {
      await sample(elapsed);
      next = elapsed + 30;
    }
    await sleep(50);
  }
  await sample(Math.floor((performance.now()-start)/1000));
} catch (err) {
  console.error(tail.replaceAll(token, '***'));
  throw err;
} finally {
  ws?.close();
  child.kill('SIGTERM');
  const kill = setTimeout(() => child.kill('SIGKILL'), 10000);
  const [code, signal] = await exited;
  clearTimeout(kill);
  fs.rmSync(dir, {recursive:true, force:true});
  assert.equal(code, 143, 'unexpected shutdown '+code+' '+signal);
  for (const pid of workerPids) {
    assert.throws(() => process.kill(pid, 0), {code:'ESRCH'}, 'worker survived shutdown');
  }
}
report({phase:stopping ? 'stopped' : 'passed', ...counts});
