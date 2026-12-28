// Run with Node 20+ and a vhttpd binary built with WITH_VAULT=1.
// Every listener is loopback-only. Proxies record the handshake and close.
import { healthFixture } from './egress_health_fixture.mjs'
import assert from 'node:assert/strict'
import { execFileSync, spawn } from 'node:child_process'
import { randomBytes, randomUUID } from 'node:crypto'
import { once } from 'node:events'
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import http from 'node:http'
import net from 'node:net'
import { tmpdir } from 'node:os'
import { resolve } from 'node:path'
import { setTimeout as sleep } from 'node:timers/promises'

const profile = process.argv[3] || 'node'
assert.ok(['node', 'script'].includes(profile))
const binary = resolve(process.argv[2] || './vhttpd')
const cwd = mkdtempSync(resolve(tmpdir(), 'egress-test-'))
const opts = { cwd, env: { ...process.env, HOME: cwd, XDG_CONFIG_HOME: cwd + '/.config' } }
const id = randomUUID()
const config = cwd + '/vhttpd.toml'
const servers = []
const seen = []
let child, revision

async function listen(server) {
  servers.push(server)
  server.listen(0, '127.0.0.1')
  await once(server, 'listening')
  return server.address().port
}

function edit(action, fields = {}) {
  const input = JSON.stringify({
    app_id: id, installation_id: '', include_import_status: true,
    change: { action: 'profile_network_' + action, expected: revision, ...fields }
  })
  const view = execFileSync(binary, ['--workbench-application-variables', config, 'probe'], { ...opts, input })
  revision = JSON.parse(view).catalog.network_revision
  assert.equal(typeof revision, 'string')
  return JSON.parse(view).catalog
}

function proxy(type, tag = type) {
  return net.createServer(socket => {
    let greeting = true
    let data = Buffer.alloc(0)
    socket.setTimeout(3000, () => socket.destroy())
    socket.on('error', () => {})
    socket.on('data', chunk => {
      data = Buffer.concat([data, chunk])
      if (type === 'http') {
        if (!data.includes('\r\n')) return
        if (data.toString().startsWith('CONNECT http.example.test:443 ')) seen.push(tag)
      } else if (greeting) {
        if (data.length < 2 || data.length < 2 + data[1]) return
        assert.equal(data[0], 5)
        greeting = false
        data = Buffer.alloc(0)
        socket.write(Buffer.from([5, 0]))
        return
      } else {
        if (data.length < 5 || data.length < data[4] + 7) return
        if (data[0] === 5 && data[1] === 1 && data.includes('socks5.example.test')) seen.push(tag)
      }
      socket.destroy()
    })
  })
}

try {
  const ports = []
  for (const name of ['direct', 'blocked']) {
    ports.push(await listen(http.createServer((req, res) => {
      seen.push(name)
      res.end(name)
    })))
  }
  const targets = ['https://http.example.test/', 'https://socks5.example.test/',
    ...ports.map(p => 'http://127.0.0.1:' + p + '/')]
  const port = await listen(net.createServer())
  const admin = await listen(net.createServer())
  for (const s of servers.splice(-2)) await new Promise(done => s.close(done))
  mkdirSync(cwd + '/app')
  writeFileSync(cwd + '/app/app.json', JSON.stringify({
    id, name: 'probe', version: '1.0.0', entry: 'component.toml', schema_version: 1
  }))
  writeFileSync(config, `version = 2
include = ["app/component.toml"]
[server]
pid_file = "server.pid"
[observability]
event_log = "events.ndjson"
[listeners.admin]
protocol = "http"
transport = "tcp"
host = "127.0.0.1"
port = ${admin}
[control]
listener = "listener:admin"
token = "${randomBytes(32).toString('hex')}"
`)
  writeFileSync(cwd + '/app/component.toml', `version = 2
[listeners.probe]
protocol = "http"
transport = "tcp"
host = "127.0.0.1"
port = ${port}
[engines.probe]
kind = "vjsx"
entry = "app.mts"
module_root = "."
runtime_profile = "${profile}"
thread_count = 1
enable_network = true
promise_timeout_ms = 15000
[adapters.probe]
kind = "http-handler"
engine = "engine:probe"
[[pipelines]]
id = "probe.http"
group = "probe"
ingress = "listener:probe"
match.paths = ["*"]
egress = "adapter:probe"
`)
  writeFileSync(cwd + '/app/app.mts', `let iteration = 0; export async function http(ctx) {
    const results = []
    const targets = ${JSON.stringify(targets)}
    const urls = ctx.path === '/business' ? ['https://health.example.test/business'] : ctx.path === '/test' ? targets : ctx.path === '/direct' ? [targets[2]] : ctx.path === '/proxy' ? [targets[0]] : []
    for (const url of urls) {
      try { results.push((await fetch(url, {redirect:'error'})).status) }
      catch { results.push('error') }
    }
    return ctx.json({results, iteration: ++iteration},200)
  }`)
  edit('list')
  const health = process.argv[4] === '--health' ? await healthFixture({cwd,env:opts.env,listen,edit}) : null
  for (const type of ['http', 'socks5']) {
    const server = '127.0.0.1:' + await listen(proxy(type))
    edit('create', { name: type, profile: { type, name: type, values: { server } } })
  }
  edit('save', { value: ['DOMAIN,http.example.test,http', 'DOMAIN-SUFFIX,example.test,socks5',
    'DST-PORT,' + ports[1] + ',REJECT', 'IP-CIDR,127.0.0.0/8,DIRECT', 'MATCH,REJECT'].join('\n') })
  child = spawn(binary, ['--config', config], { ...opts, stdio: 'ignore' })
  const base = 'http://127.0.0.1:' + port
  for (let i = 0; i < 60; i++) {
    assert.equal(child.exitCode, null)
    if (await fetch(base, {signal: AbortSignal.timeout(1000)}).catch(() => false)) break
    await sleep(100)
  }
  const res = await fetch(base + '/test', {signal: AbortSignal.timeout(15000)})
  assert.deepEqual((await res.json()).results, [0, 0, 200, 'error'])
  assert.deepEqual(seen, ['http', 'socks5', 'direct'])
  const poll = async expected => {
    for (let i = 0; i < 50; i++) {
      const result = await (await fetch(base + '/direct', {signal: AbortSignal.timeout(3000)})).json()
      if (result.results[0] === expected) return result.iteration
      await sleep(100)
    }
    assert.fail('live route did not converge to ' + expected)
  }
  const start = await poll(200)
  edit('save', {value: 'DOMAIN,http.example.test,http\nMATCH,REJECT'})
  assert.ok(await poll('error') > start, 'active policy edit reset JS state')
  const rotated = '127.0.0.1:' + await listen(proxy('http', 'rotated'))
  edit('rotate', {name: 'http', profile: {type: 'http', name: 'http', values: {server: rotated}}})
  for (let i = 0; i < 40 && seen.at(-1) !== 'rotated'; i++) {
    await sleep(100)
    await fetch(base + '/proxy', {signal: AbortSignal.timeout(3000)})
  }
  assert.equal(seen.at(-1), 'rotated')
  edit('save', {value: 'MATCH,DIRECT'})
  assert.ok(await poll(200) > start, 'rotation reset JS state')
  const path = cwd + '/.runtime/network/store/exits.json'
  const encrypted = readFileSync(path)
  writeFileSync(path, 'corrupt')
  await poll('error')
  writeFileSync(path, encrypted)
  await poll(200)
  edit('save', {value: ''})
  await sleep(1600)
  await poll(200)
  edit('save', {value: 'MATCH,REJECT'})
  await poll('error')
  edit('save', {value: ''})
  await poll(200)
  if (health) await health(base)
  assert.equal(child.exitCode, null)
  assert.ok(!seen.includes('blocked'))
  console.log('PASS hot edit, proxy rotation, fail closed, recovery, remove and reattach')
  console.log('PASS HTTP CONNECT, SOCKS5, IPv4 direct, port rejection')
} finally {
  if (child && child.exitCode === null && child.signalCode === null) {
    const exit = once(child, 'exit')
    child.kill()
    await exit
  }
  for (const s of servers) s.close()
  rmSync(cwd, { recursive: true, force: true })
}
