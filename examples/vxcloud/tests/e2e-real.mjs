import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import net from 'node:net';

const BASE = process.env.VXCLOUD_BASE_URL;
const RELAY_HOST = '127.0.0.1';
const RELAY_PORT = Number(process.env.VXCLOUD_RELAY_PORT);
const ADMIN_TOKEN = process.env.VXCLOUD_ADMIN_TOKEN;

async function httpJson(path, {method = 'GET', token, body} = {}) {
  const res = await fetch(BASE + path, {
    method,
    headers: {
      ...(body !== undefined ? {'content-type': 'application/json'} : {}),
      ...(token ? {authorization: 'Bearer ' + token} : {}),
    },
    body: body !== undefined ? JSON.stringify(body) : undefined,
  });
  const text = await res.text();
  let json;
  try { json = JSON.parse(text); } catch (_) { json = text; }
  return {status: res.status, body: json};
}

class RawWsClient {
  constructor(socket) {
    this.socket = socket;
    this.buf = Buffer.alloc(0);
    this.frames = [];
    this.waiters = [];
    this.closed = false;
    socket.on('data', chunk => {
      this.buf = Buffer.concat([this.buf, chunk]);
      this.parse();
    });
    socket.on('close', () => {
      this.closed = true;
      for (const w of this.waiters.splice(0)) w.reject(new Error('ws closed'));
    });
    socket.on('error', err => {
      this.closed = true;
      for (const w of this.waiters.splice(0)) w.reject(err);
    });
  }

  static connect(host, port, reqPath, token) {
    return new Promise((resolve, reject) => {
      const socket = net.createConnection({host, port});
      const key = crypto.randomBytes(16).toString('base64');
      let headerBuf = Buffer.alloc(0);
      const onData = chunk => {
        headerBuf = Buffer.concat([headerBuf, chunk]);
        const idx = headerBuf.indexOf('\r\n\r\n');
        if (idx === -1) return;
        socket.off('data', onData);
        const head = headerBuf.subarray(0, idx).toString('utf8');
        if (!head.startsWith('HTTP/1.1 101 ')) return reject(new Error('WS upgrade failed: ' + head.split('\r\n')[0]));
        const client = new RawWsClient(socket);
        const rest = headerBuf.subarray(idx + 4);
        if (rest.length > 0) { client.buf = rest; client.parse(); }
        resolve(client);
      };
      socket.on('error', reject);
      socket.on('data', onData);
      socket.on('connect', () => {
        socket.write(
          `GET ${reqPath} HTTP/1.1\r\nHost: ${host}:${port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n`
          + `Sec-WebSocket-Key: ${key}\r\nSec-WebSocket-Version: 13\r\n`
          + (token ? `Authorization: Bearer ${token}\r\n` : '')
          + `\r\n`,
        );
      });
    });
  }

  parse() {
    while (this.buf.length >= 2) {
      const op = this.buf[0] & 0x0f;
      const masked = (this.buf[1] & 0x80) !== 0;
      let len = this.buf[1] & 0x7f;
      let offset = 2;
      if (len === 126) {
        if (this.buf.length < 4) return;
        len = this.buf.readUInt16BE(2);
        offset = 4;
      } else if (len === 127) {
        if (this.buf.length < 10) return;
        len = Number(this.buf.readBigUInt64BE(2));
        offset = 10;
      }
      const need = offset + (masked ? 4 : 0) + len;
      if (this.buf.length < need) return;
      let maskKey;
      if (masked) { maskKey = this.buf.subarray(offset, offset + 4); offset += 4; }
      const payload = Buffer.from(this.buf.subarray(offset, offset + len));
      this.buf = this.buf.subarray(offset + len);
      if (masked) for (let i = 0; i < payload.length; i++) payload[i] ^= maskKey[i % 4];
      if (op === 8) { this.socket.end(); return; }
      if (op === 9) { this.sendRaw(10, payload); continue; }
      if (op !== 1 && op !== 2) continue;
      const text = payload.toString('utf8');
      if (this.waiters.length > 0) this.waiters.shift().resolve(text);
      else this.frames.push(text);
    }
  }

  sendRaw(op, payloadBuf) {
    const mask = crypto.randomBytes(4);
    let head;
    if (payloadBuf.length < 126) {
      head = Buffer.from([0x80 | op, 0x80 | payloadBuf.length]);
    } else if (payloadBuf.length <= 65535) {
      head = Buffer.alloc(4);
      head[0] = 0x80 | op; head[1] = 0x80 | 126; head.writeUInt16BE(payloadBuf.length, 2);
    } else {
      head = Buffer.alloc(10);
      head[0] = 0x80 | op; head[1] = 0x80 | 127; head.writeBigUInt64BE(BigInt(payloadBuf.length), 2);
    }
    const masked = Buffer.alloc(payloadBuf.length);
    for (let i = 0; i < payloadBuf.length; i++) masked[i] = payloadBuf[i] ^ mask[i % 4];
    this.socket.write(Buffer.concat([head, mask, masked]));
  }

  sendJson(obj) {
    this.sendRaw(1, Buffer.from(JSON.stringify(obj), 'utf8'));
  }

  recvJson(timeoutMs = 10000) {
    if (this.frames.length > 0) return Promise.resolve(JSON.parse(this.frames.shift()));
    if (this.closed) return Promise.reject(new Error('ws closed'));
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error('ws recv timeout')), timeoutMs);
      this.waiters.push({
        resolve: text => { clearTimeout(timer); resolve(JSON.parse(text)); },
        reject: err => { clearTimeout(timer); reject(err); },
      });
    });
  }

  async rpc(route, payload = {}) {
    const id = 'rpc-' + crypto.randomBytes(6).toString('hex');
    this.sendJson({
      version: 1,
      kind: 'open',
      id,
      request_id: id,
      trace_id: id,
      channel_id: id,
      route,
      metadata: {relay_id: 'workbench', node_id: 'e2e-client'},
      headers: {'content-type': 'application/json'},
      body: JSON.stringify(payload),
    });
    const reply = await this.recvJson(15000);
    let parsed = reply.body || '';
    try { parsed = JSON.parse(reply.body || '{}'); } catch (_) {}
    return {
      status: Number(reply.metadata?.status || 200),
      body: parsed,
      raw: reply,
    };
  }

  close() {
    try { this.sendRaw(8, Buffer.from([3, 232])); } catch (_) {}
    this.socket.end();
  }
}

async function connectRelay(nodeId, token) {
  const ws = await RawWsClient.connect(RELAY_HOST, RELAY_PORT, '/relay', token);
  ws.sendJson({
    version: 1,
    kind: 'hello',
    id: 'hello-' + nodeId,
    trace_id: 'trace-' + nodeId,
    metadata: {node_id: nodeId, relay_id: 'workbench', mode: 'agent', carrier: 'websocket', max_channels: '16'},
    headers: {authorization: 'Bearer ' + token},
  });
  const ack = await ws.recvJson(10000);
  return {ws, ack};
}

async function main() {
  // 1. Health & Console UI
  const health = await httpJson('/healthz');
  assert.equal(health.status, 200);
  assert.equal(health.body.service, 'vxcloud');
  const html = await fetch(BASE + '/console').then(r => r.text());
  assert.ok(html.includes('vxcloud'));

  // 2. Invite & Dual Developer Registration
  const inv = await httpJson('/api/admin/invites', {method: 'POST', token: ADMIN_TOKEN, body: {code: 'E2E-REAL', maxUses: 2}});
  assert.equal(inv.status, 201);

  const origin='https://cloud.vman.pub'
  const grant=(name,mode)=>({mode,code:name.repeat(64),verifier:'e'.repeat(64),accepted:true,inviteCode:'E2E-REAL'})
  for(const route of ['login','register']){
    assert.equal((await httpJson('/api/console/'+route,{method:'POST',body:{}})).status,410)
  }
  const activate=async name=>{
    const res=await fetch(BASE+'/api/console/vman',{method:'POST',headers:{origin,'content-type':'application/json'},body:JSON.stringify(grant(name,'activate'))})
    const body=await res.json()
    assert.equal(res.status,200,body?.error?.code)
    return {body}
  }
  const alice=await activate('a'),bob=await activate('b')
  // Browser sessions and non-browser Bearer sessions are independent.
  const dashboard = async (op, tag='new', cookie='', method='POST', body={}, origin='https://cloud.vman.pub') => {
    const res=await fetch(BASE+'/api/console/'+op,{
      method, headers:{origin,cookie,'x-vxcloud-session':tag,'content-type':'application/json'},
      body:method==='POST'?JSON.stringify(body):undefined,
    });
    const data=await res.json();
    return {status:res.status,data,cookie:res.headers.get('set-cookie')||''};
  };
  const login=await dashboard('vman','new','','POST',grant('a','login'));
  assert.equal(login.status,200,login.data?.error?.code);
  assert.ok(!login.data.token && login.data.session);
  assert.ok(login.cookie.includes('HttpOnly') && login.cookie.includes('SameSite=Strict'));
  assert.ok(login.cookie.includes('Max-Age=28800') && login.cookie.includes('Path=/api/console/'));
  const tag=login.data.session, cookie=login.cookie.split(';')[0];
  assert.ok((await dashboard('session','new',cookie)).data.session===tag);
  assert.equal((await dashboard('me',tag,cookie,'GET')).data.user.userId,alice.body.user.userId);
  assert.equal((await dashboard('me','stale',cookie,'GET')).status,401);
  assert.equal((await dashboard('me','new',cookie,'GET')).status,401);
  assert.equal((await dashboard('logout',tag,cookie,'POST',{},'https://other.invalid')).status,403);
  const logout=await dashboard('logout',tag,cookie);
  assert.equal(logout.status,200);
  assert.ok(logout.cookie.includes('Max-Age=0'));
  assert.equal((await dashboard('session','new',cookie)).data.session,null);
  assert.equal((await dashboard('me',tag,cookie,'GET')).status,401);
  console.log('PASS console cookie, restore, tab isolation, logout and replay');

  const alicePrj = await httpJson('/api/console/projects', {method: 'POST', token: alice.body.token, body: {name: 'AliceShop'}});
  const aliceEnv = await httpJson('/api/console/envs', {method: 'POST', token: alice.body.token, body: {projectId: alicePrj.body.project.projectId, name: 'prod', wxAppId: 'wx_alice_real', wxAppSecret: 'sec_alice_real'}});
  const alicePat = await httpJson('/api/console/tokens', {method: 'POST', token: alice.body.token, body: {name: 'alice-wb'}});

  const bobPrj = await httpJson('/api/console/projects', {method: 'POST', token: bob.body.token, body: {name: 'BobShop'}});
  const bobEnv = await httpJson('/api/console/envs', {method: 'POST', token: bob.body.token, body: {projectId: bobPrj.body.project.projectId, name: 'prod', wxAppId: 'wx_bob_real', wxAppSecret: 'sec_bob_real'}});
  const bobPat = await httpJson('/api/console/tokens', {method: 'POST', token: bob.body.token, body: {name: 'bob-wb'}});

  const aliceEnvId = aliceEnv.body.environment.envId;
  const bobEnvId = bobEnv.body.environment.envId;

  // 3. Real vhttpd Multi-Session Authenticated Relay Hub!
  const bad = await connectRelay('bad-node', 'vxc_pat_invalid');
  assert.equal(bad.ack.kind, 'error');
  bad.ws.close();

  const aliceConn = await connectRelay('alice-wb', alicePat.body.token);
  assert.equal(aliceConn.ack.kind, 'hello_ack');
  assert.equal(aliceConn.ack.metadata.principal_id, alice.body.user.userId);

  const bobConn = await connectRelay('bob-wb', bobPat.body.token);
  assert.equal(bobConn.ack.kind, 'hello_ack');
  assert.equal(bobConn.ack.metadata.principal_id, bob.body.user.userId);

  // 4. Both Alice & Bob concurrently use Relay RPC without evicting each other
  const capsA = await aliceConn.ws.rpc('workbench/remote/capabilities');
  assert.equal(capsA.status, 200);
  assert.equal(capsA.body.mode, 'managed_env');
  assert.equal(capsA.body.principal.id, alice.body.user.userId);
  assert.ok(!capsA.body.principal.email);

  const envsB = await bobConn.ws.rpc('workbench/remote/envs.list');
  assert.equal(envsB.status, 200);
  assert.equal(envsB.body.environments.length, 1);
  assert.equal(envsB.body.environments[0].env_id, bobEnvId);

  // Cross-tenant deploy via real Relay must be blocked
  const cross = await bobConn.ws.rpc('workbench/remote/deploy.prepare', {
    env_id: aliceEnvId,
    files: [{path: 'cloudfunctions/evil/index.js', data_base64: Buffer.from('exports.main=()=>1').toString('base64')}],
  });
  assert.equal(cross.status, 404);

  // 5. Alice deploys real cloud function v1 via Relay -> real PGSQL JSONB CRUD!
  const fnV1 = `
const cloud = require('wx-server-sdk');
cloud.init({env: cloud.DYNAMIC_CURRENT_ENV});
const db = cloud.database();
exports.main = async event => {
  const {APPID, OPENID} = cloud.getWXContext();
  if (event.title) {
    await db.collection('todos').add({data: {title: event.title, owner: OPENID, ver: 'v1'}});
  }
  const list = await db.collection('todos').where({owner: OPENID}).get();
  return {ver: 'v1', appId: APPID, openId: OPENID, envVar: process.env.APP_GREETING || '', count: list.data.length};
};`;
  const prep1 = await aliceConn.ws.rpc('workbench/remote/deploy.prepare', {
    env_id: aliceEnvId,
    files: [{path: 'cloudfunctions/todo/index.js', data_base64: Buffer.from(fnV1).toString('base64')}],
  });
  assert.equal(prep1.status, 200);
  assert.deepEqual(prep1.body.functions, ['todo']);
  const commit1 = await aliceConn.ws.rpc('workbench/remote/deploy.commit', {
    env_id: aliceEnvId, deployment_id: prep1.body.deployment_id, note: 'v1',
  });
  assert.equal(commit1.status, 200);
  const relV1 = commit1.body.release_id;

  // Upsert custom env var via Relay
  const setVar = await aliceConn.ws.rpc('workbench/remote/vars.upsert', {
    env_id: aliceEnvId, set: [{key: 'APP_GREETING', value: 'hello-cloud-vman-pub', is_secret: false}],
  });
  assert.equal(setVar.status, 200);

  // Mini Program login & call v1 (real vjsx + real PostgreSQL JSONB!)
  const mpLogin = await httpJson(`/v1/${aliceEnvId}/auth/login`, {method: 'POST', body: {code: 'mp_code_1'}});
  assert.equal(mpLogin.status, 200);
  const call1 = await httpJson(`/v1/${aliceEnvId}/functions/todo`, {
    method: 'POST', token: mpLogin.body.token, body: {title: 'deploy vxcloud to cloud.vman.pub'},
  });
  assert.equal(call1.status, 200);
  assert.equal(call1.body.result.ver, 'v1');
  assert.equal(call1.body.result.appId, 'wx_alice_real');
  assert.equal(call1.body.result.envVar, 'hello-cloud-vman-pub');
  assert.equal(call1.body.result.count, 1);

  // Bob deploys same function -> isolated PGSQL tenant sees 0 rows
  const bobPrep = await bobConn.ws.rpc('workbench/remote/deploy.prepare', {
    env_id: bobEnvId,
    files: [{path: 'cloudfunctions/todo/index.js', data_base64: Buffer.from(fnV1).toString('base64')}],
  });
  await bobConn.ws.rpc('workbench/remote/deploy.commit', {env_id: bobEnvId, deployment_id: bobPrep.body.deployment_id});
  const bobMp = await httpJson(`/v1/${bobEnvId}/auth/login`, {method: 'POST', body: {code: 'mp_code_1'}});
  const bobCall = await httpJson(`/v1/${bobEnvId}/functions/todo`, {method: 'POST', token: bobMp.body.token, body: {}});
  assert.equal(bobCall.status, 200);
  assert.equal(bobCall.body.result.count, 0);

  // 6. Zero-downtime v2 release & rollback to v1 via Relay (zero vhttpd restart!)
  const fnV2 = fnV1.replace("'v1'", "'v2'").replace("ver: 'v1'", "ver: 'v2'");
  const prep2 = await aliceConn.ws.rpc('workbench/remote/deploy.prepare', {
    env_id: aliceEnvId,
    files: [{path: 'cloudfunctions/todo/index.js', data_base64: Buffer.from(fnV2).toString('base64')}],
  });
  assert.equal(prep2.body.files[0].action, 'replace');
  await aliceConn.ws.rpc('workbench/remote/deploy.commit', {env_id: aliceEnvId, deployment_id: prep2.body.deployment_id, note: 'v2'});
  const call2 = await httpJson(`/v1/${aliceEnvId}/functions/todo`, {method: 'POST', token: mpLogin.body.token, body: {}});
  assert.equal(call2.status, 200);
  assert.equal(call2.body.result.ver, 'v2');
  assert.equal(call2.body.result.count, 1);

  const rb = await aliceConn.ws.rpc('workbench/remote/deploy.rollback', {env_id: aliceEnvId, release_id: relV1});
  assert.equal(rb.status, 200);
  const call3 = await httpJson(`/v1/${aliceEnvId}/functions/todo`, {method: 'POST', token: mpLogin.body.token, body: {}});
  assert.equal(call3.status, 200);
  assert.equal(call3.body.result.ver, 'v1');

  // 7. Function logs recorded in real PGSQL & queryable via Relay
  const logs = await aliceConn.ws.rpc('workbench/remote/logs.query', {env_id: aliceEnvId});
  assert.equal(logs.status, 200);
  assert.ok(logs.body.logs.length >= 3);

  // 8. Concurrent Takeover control via real Relay (Bob forbidden on Alice's env; both allowed on own env)
  const tkBad = await bobConn.ws.rpc('debug/control', {action: 'start', app_id: aliceEnvId, accounts: ['op_a'], ttl_ms: 60000});
  assert.equal(tkBad.status, 403);
  const tkAlice = await aliceConn.ws.rpc('debug/control', {action: 'start', app_id: aliceEnvId, accounts: ['op_a'], ttl_ms: 60000});
  assert.equal(tkAlice.status, 200);
  assert.equal(tkAlice.body.active, true);
  const tkBob = await bobConn.ws.rpc('debug/control', {action: 'start', app_id: bobEnvId, accounts: ['op_b'], ttl_ms: 60000});
  assert.equal(tkBob.status, 200);
  assert.equal(tkBob.body.active, true);

  aliceConn.ws.close();
  bobConn.ws.close();
  console.log('REAL VHTTPD + VJSX + PGSQL + MULTI-SESSION RELAY E2E PASSED!');
}

main().catch(err => {
  console.error('E2E FAILED:', err);
  process.exit(1);
});
