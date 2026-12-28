// Simulate two HTTPS egress paths without public traffic or real credentials.
// The CA is trusted only in the child process and removed by its test harness.
import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { readFileSync } from 'node:fs'
import http from 'node:http'
import https from 'node:https'
import net from 'node:net'
import { setTimeout as sleep } from 'node:timers/promises'

export async function healthFixture({cwd, env, listen, edit}) {
  const key = cwd + '/probe.key', cert = cwd + '/probe.crt'
  const tlsEnv = {...process.env}
  delete tlsEnv.DYLD_LIBRARY_PATH
  execFileSync('openssl', ['req','-x509','-newkey','rsa:2048','-nodes','-days','1',
    '-subj','/CN=health.example.test','-addext','subjectAltName=DNS:health.example.test',
    '-keyout',key,'-out',cert], {stdio:'ignore',env:tlsEnv})
  env.SSL_CERT_FILE = cert
  const up = {main:true, spare:true}
  const received = []
  for (const name of Object.keys(up)) {
    const target = await listen(https.createServer({key:readFileSync(key),cert:readFileSync(cert)}, (req,res) => {
      assert.equal(req.headers.authorization, undefined)
      assert.equal(req.headers.cookie, undefined)
      if (req.url === '/check') res.writeHead(up[name] ? 204 : 503)
      else {
        assert.equal(req.url, '/business')
        received.push(name)
        res.writeHead(200)
      }
      res.end()
    }))
    const proxy = http.createServer()
    proxy.on('connect', (req,client,head) => {
      assert.equal(req.url,'health.example.test:443')
      const socket = net.connect(target,'127.0.0.1', () => {
        client.write('HTTP/1.1 200 Connection Established\r\n\r\n')
        socket.write(head)
        socket.pipe(client).pipe(socket)
      })
      client.on('error',()=>socket.destroy())
      socket.on('error',()=>client.destroy())
    })
    const server = '127.0.0.1:' + await listen(proxy)
    edit('create',{name,profile:{type:'http',name,values:{server}}})
  }
  return async base => {
    const health = {primary:'main',backup:'spare',url:'https://health.example.test/check',
      expected:204, interval_s:5,timeout_s:3,failures:2,successes:2}
    edit('save',{value:'DOMAIN,health.example.test,main\nMATCH,REJECT',health})
    async function waitFor(active, state) {
      let report
      for (let i=0;i<32;i++) {
        await sleep(500)
        report = edit('list').health_report
        if (report && !report.stale && report.active===active && report.primary.state===state &&
            report.backup.state!=='unknown') return report
      }
      assert.fail('health did not converge: '+JSON.stringify(report))
    }
    async function business(expected) {
      const before = received.length
      const result = await (await fetch(base+'/business',{signal:AbortSignal.timeout(5000)})).json()
      assert.deepEqual(result.results,[expected ? 200 : 'error'])
      assert.deepEqual(received.slice(before),expected?[expected]:[])
    }
    await waitFor('main','up')
    await business('main')
    up.main=false
    await waitFor('spare','down')
    await business('spare')
    up.spare=false
    await waitFor('REJECT','down')
    await business(null)
    up.main=true
    const recovered=await waitFor('main','up')
    assert.equal(recovered.switches,3)
    assert.ok(recovered.switched_at>0)
    await business('main')
    console.log('PASS active HTTPS probes, failover, both unavailable, recovery and no replay')
  }
}
