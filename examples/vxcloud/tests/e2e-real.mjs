import {taskTest} from './tasks-e2e.mjs';
import {developerTest,deployTest} from './developer-e2e.mjs';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import net from 'node:net';
import fs from 'node:fs';
import path from 'node:path';

const BASE = process.env.VXCLOUD_BASE_URL;
const RELAY_HOST = '127.0.0.1';
const RELAY_PORT = Number(process.env.VXCLOUD_RELAY_PORT);
const ADMIN_TOKEN = process.env.VXCLOUD_ADMIN_TOKEN;

async function httpJson(path, {method = 'GET', token, body, step} = {}) {
  const res = await fetch(BASE + path, {
    method,
    headers: {
      ...(body !== undefined ? {'content-type': 'application/json'} : {}),
      ...(step ? {'x-vman-code':step.repeat(64), 'x-vman-verifier':'e'.repeat(64)} : {}),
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
  assert.equal((await httpJson('/healthz/debug')).body.service,'vxcloud-debug');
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
  const aliceEnv = await httpJson('/api/console/envs', {method: 'POST', token: alice.body.token, step: 'a', body: {projectId: alicePrj.body.project.projectId, name: 'prod', wxAppId: 'wx_alice_real', wxAppSecret: 'sec_alice_real'}});
  const alicePat = await httpJson('/api/console/tokens', {method: 'POST', token: alice.body.token, step: 'a', body: {name: 'alice-wb',scopes:'envs,deploy,rollback,vars,logs,takeover,tasks'}});

  const bobPrj = await httpJson('/api/console/projects', {method: 'POST', token: bob.body.token, body: {name: 'BobShop'}});
  const bobEnv = await httpJson('/api/console/envs', {method: 'POST', token: bob.body.token, step: 'b', body: {projectId: bobPrj.body.project.projectId, name: 'prod', wxAppId: 'wx_bob_real', wxAppSecret: 'sec_bob_real'}});
  const bobPat = await httpJson('/api/console/tokens', {method: 'POST', token: bob.body.token, step: 'b', body: {name: 'bob-wb'}});

  const aliceEnvId = aliceEnv.body.environment.envId;
  const bobEnvId = bobEnv.body.environment.envId;

  const editor = await fetch(BASE + '/studio-document.js');
  assert.equal(editor.status, 200);
  assert.ok((await editor.text()).includes('StudioEditors'));
  const web = (op, data) => httpJson('/api/console/functions/' + op, {
    method:'POST', token:alice.body.token, step:'a',
    body:{env_id:aliceEnvId, name:'hello', release_id:'', ...data},
  });
  assert.equal((await web('list', {env_id:bobEnvId})).status, 404);
  assert.deepEqual((await web('list')).body.functions, []);
  const source = "exports.main = event => require('./lib/echo')(event)";
  const draft = await web('publish', {changes:[
    {path:'index.js', source},
    {path:'lib/echo.js', source:"module.exports = e => e.message + require('../suffix.json').suffix"},
    {path:'suffix.json', source:'{"suffix":"!"}'},
  ]});
  assert.equal(draft.status, 200, JSON.stringify(draft.body));
  const release_id = draft.body.release_id;
  assert.equal((await web('read', {release_id})).body.source, source);
  assert.equal((await web('publish', {source})).status, 409);
  const tested = await web('invoke', {release_id, event:{message:'你好'}});
  assert.equal(tested.body.result, '你好!', JSON.stringify(tested.body));
  assert.equal((await web('read', {release_id, path:'suffix.json'})).body.source, '{"suffix":"!"}');
  assert.equal((await fetch(BASE + '/functions.js')).status, 200);
  console.log('PASS Studio asset, online publish, source, conflict and invocation');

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

  // Same project, separate environments. All keys are server-derived.
  const dev = await httpJson('/api/console/envs', {method:'POST', token:alice.body.token, step:'a',
    body:{projectId:alicePrj.body.project.projectId, name:'dev',wxAppId:'wx1234567890abcdef',wxAppSecret:'fixture'}});
  const devId = dev.body.environment.envId;
  const challenge=crypto.randomBytes(32).toString('hex');
  const previewTicket=(user,env_id)=>httpJson('/api/console/preview/grant',{method:'POST',token:user.body.token,
    body:{env_id,challenge,origin:BASE}});
  if(process.env.VXCLOUD_LEGACY_PREVIEW==='1'){
    assert.equal((await previewTicket(bob,devId)).status,404);
    assert.equal((await previewTicket(alice,aliceEnvId)).status,403);
    const ticket=await previewTicket(alice,devId);
    assert.equal(ticket.status,200);
    const check=(conn,fields={})=>conn.ws.rpc('workbench/remote/preview.verify',
      {env_id:devId,origin:BASE,challenge,...ticket.body,...fields});
    assert.equal((await check(bobConn)).status,404);
    assert.equal((await check(aliceConn,{challenge:'0'.repeat(64)})).status,403);
    assert.equal((await check(aliceConn,{origin:'https://another.test'})).status,403);
    assert.equal((await check(aliceConn)).body.verified,true);
    console.log('PASS preview console/Relay proof, origin, dev only, tenant boundary');

    const {previewE2E}=await import('./preview-cloud-e2e.mjs');
    await previewE2E({httpJson,alice,bob,aliceConn,bobConn,devId,aliceEnvId});
  }else{
    assert.equal((await previewTicket(alice,devId)).status,404);
    assert.equal((await httpJson('/api/console/preview/cloud',{method:'POST',token:alice.body.token,
      body:{env_id:devId,action:'status'}})).status,404);
    assert.equal((await httpJson('/preview.js')).status,404);
    const caps=await aliceConn.ws.rpc('workbench/remote/capabilities',{env_id:devId});
    assert(!caps.body.capabilities.some(c=>c.startsWith('preview.')));
    console.log('PASS native default, preview control and client disabled');
  }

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
exports.main = async (event,context) => {
  if(event.$url==='fill')return cloud.uploadFile({cloudPath:'capacity.bin',fileContent:Buffer.alloc(10485760,1)});
  if(event.$url==='capacity'){
    const write=async database=>database.collection('capacity').add({data:{_id:'big',pad:'x'.repeat(65536)}});
    return event.tx?db.runTransaction(write):write(db);
  }
  if(event.$url==='nested')return (await cloud.callFunction({name:'todo',data:{$url:'clock'}})).result;
  if(event.$url==='transient'){
    if(!context.task || context.task.retryCount===0)throw Error('temporary');
    return {ok:true};
  }
  const {APPID, OPENID} = cloud.getWXContext();
  if (event.$url === 'clock') return {time:db.serverDate()};
  if (event.$url === 'wechat') {
    if (process.env.VXCLOUD_MASTER_KEY || process.env.WECHAT_APP_SECRET) throw Error('host credential exposed');
    const check = await cloud.openapi.security.msgSecCheck({version:2,scene:1,content:'fixture'});
    const qr = await cloud.openapi.wxacode.get({path:'pages/index/index'});
    const sent = await cloud.openapi.subscribeMessage.send({touser:event.target || OPENID,
      templateId:'template',data:{thing1:{value:'fixture'}}});
    return {suggest:check.result.suggest,bytes:qr.buffer.length,sent:sent.errCode};
  }
  if (event.$url === 'avatar') return {url:await cloud.getProfileAvatarURL(event.query)};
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
  const clock = await httpJson('/v1/'+aliceEnvId+'/functions/todo',{method:'POST',token:mpLogin.body.token,body:{$url:'clock'}});
  assert.equal(clock.status,200);
  assert.ok(Number.isFinite(Date.parse(clock.body.result.time)));
  // Bob deploys same function -> isolated PGSQL tenant sees 0 rows
  const bobPrep = await bobConn.ws.rpc('workbench/remote/deploy.prepare', {
    env_id: bobEnvId,
    files: [{path: 'cloudfunctions/todo/index.js', data_base64: Buffer.from(fnV1).toString('base64')}],
  });
  await bobConn.ws.rpc('workbench/remote/deploy.commit', {env_id: bobEnvId, deployment_id: bobPrep.body.deployment_id});
  if(process.env.VXCLOUD_TASK_TEST_ONLY==='1'){
    await taskTest({httpJson,alice,bob,aliceEnvId,bobEnvId,devId,aliceConn,bobConn,resource});
    aliceConn.ws.close();bobConn.ws.close();
    return;
  }
  const invokeWechat = (token, body) => httpJson('/v1/'+aliceEnvId+'/functions/todo',{method:'POST',token,body});
  const nested=await invokeWechat(mpLogin.body.token,{$url:'nested',secret:'never-persist'});
  assert.equal(nested.status,200,JSON.stringify(nested.body));
  const logsFor=(conn,env_id,body)=>conn.ws.rpc('workbench/remote/logs.query',{env_id,...body});
  const lookup={request_id:nested.body.requestId};
  assert.ok(lookup.request_id);
  const traceResult=await logsFor(aliceConn,aliceEnvId,lookup);
  assert.equal(traceResult.body.logs.length,1);
  const trace=traceResult.body.logs[0].trace;
  assert.equal(trace.release,relV1);
  assert.equal(trace.children[0].parent,lookup.request_id);
  assert.equal(trace.children[0].ok,true);
  assert.ok(!JSON.stringify(trace).includes('never-persist'));
  assert.equal((await logsFor(bobConn,aliceEnvId,lookup)).status,404);
  assert.equal((await logsFor(bobConn,bobEnvId,lookup)).body.logs.length,0);
  const overBudget=await invokeWechat(mpLogin.body.token,{pad:'x'.repeat(66000)});
  assert.equal(overBudget.status,429,JSON.stringify(overBudget.body));
  assert.equal(overBudget.body.error.code,'EVENT_QUOTA_EXCEEDED');
  const snapshot=await logsFor(aliceConn,aliceEnvId,{health:true});
  assert.equal(snapshot.status,200,JSON.stringify(snapshot.body));
  assert.equal(snapshot.body.health.budget.calls_limit,500);
  assert.ok(snapshot.body.health.alerts.some(a=>a.code==='rejected'));
  assert.equal((await logsFor(bobConn,aliceEnvId,{health:true})).status,404);
  assert.equal((await logsFor(bobConn,bobEnvId,{health:true})).body.health.alerts.length,0);
  console.log('PASS quota rejection, nested request trace and isolated Workbench alerts');
  assert.ok((await resource('health')).alerts.some(a=>a.code==='rejected'));
  await resource('health',{env_id:bobEnvId},404);
  for(const tx of [false,true]){
    const overflow=await invokeWechat(mpLogin.body.token,{$url:'capacity',tx});
    assert.equal(overflow.body.error?.code,'DATABASE_CAPACITY_EXCEEDED',JSON.stringify(overflow.body).slice(0,160));
    assert.equal(overflow.status,429);
  }
  await resource('import',{collection:'capacity',rows:[{_id:'small'},{_id:'big',pad:'x'.repeat(65536)}]},429);
  assert.equal((await resource('documents',{collection:'capacity'})).items.length,0);
  const bigKey={env_id:devId,collection:'capacity',id:'full'};
  await resource('create',{...bigKey,document:{pad:'x'.repeat(56000)}});
  assert.ok((await resource('health',{env_id:devId})).alerts.some(a=>a.code==='database_bytes'));
  assert.ok(!(await resource('health')).alerts.some(a=>a.code==='database_bytes'));
  await resource('create',{...bigKey,id:'overflow',document:{pad:'x'.repeat(10000)}},429);
  const devBackup=await resource('backup',{env_id:devId});
  const restoreKey={env_id:devId,id:devBackup.id};
  await resource('remove',{...bigKey,revision:(await resource('read',bigKey)).revision});
  const fillKey={...bigKey,id:'filler'};
  await resource('create',{...fillKey,document:{pad:'x'.repeat(12000)}});
  const planFull=await resource('preview',restoreKey);
  await resource('restore',{...restoreKey,token:planFull.token,mode:'missing'},429);
  await resource('read',bigKey,404);
  await resource('remove',{...fillKey,revision:(await resource('read',fillKey)).revision});
  await resource('discard',restoreKey);
  const contenders=['a','b'].map(id=>httpJson('/api/console/resources/create',{
    method:'POST',token:alice.body.token,step:'a',
    body:{...bigKey,id,document:{pad:'x'.repeat(40000)}}}));
  const responses=await Promise.all(contenders);
  assert.equal(responses.filter(r=>r.status===200).length,1,JSON.stringify(responses.map(r=>r.status)));
  const winner={...bigKey,id:responses[0].status===200?'a':'b'};
  assert.equal((await resource('documents',{...bigKey})).items.length,1);
  await resource('remove',{...winner,revision:(await resource('read',winner)).revision});
  console.log('PASS rejected over-capacity recovery and concurrent growth');
  console.log('PASS cloud, transaction, batch and environment database hard limits');
  const wx = await invokeWechat(mpLogin.body.token,{$url:'wechat'});
  assert.deepEqual(wx.body.result,{suggest:'pass',bytes:8,sent:0},JSON.stringify(wx.body));
  assert.equal((await invokeWechat(mpLogin.body.token,{$url:'wechat',target:'foreign'})).status,403);
  const other = await httpJson('/v1/'+aliceEnvId+'/auth/login',{method:'POST',body:{code:'other'}});
  const ownerOpenid = call1.body.result.openId;
  const avatar = await httpJson('/v1/'+aliceEnvId+'/storage/upload',{method:'POST', token:mpLogin.body.token,
    body:{cloudPath:'avatars/'+ownerOpenid+'_123.png',base64:'YWJj'}});
  const query = {ownerOpenid,fileID:avatar.body.fileID};
  const signedAvatar = await invokeWechat(other.body.token,{$url:'avatar',query});
  assert.equal(await (await fetch(signedAvatar.body.result.url)).text(),'abc');
  assert.equal((await invokeWechat(other.body.token,{$url:'avatar',query:{...query,ownerOpenid:'other'}})).body.result.url,null);


  const bobMp = await httpJson(`/v1/${bobEnvId}/auth/login`, {method: 'POST', body: {code: 'mp_code_1'}});
  const bobCall = await httpJson(`/v1/${bobEnvId}/functions/todo`, {method: 'POST', token: bobMp.body.token, body: {}});
  assert.equal(bobCall.status, 200);
  assert.equal(bobCall.body.result.count, 0);
  const forbidden = await httpJson('/v1/'+bobEnvId+'/functions/todo',{method:'POST',token:bobMp.body.token,body:{$url:'avatar',query}});
  assert.equal(forbidden.body.result.url,null);
  assert.equal((await httpJson('/v1/'+aliceEnvId+'/storage/delete',{method:'POST',token:mpLogin.body.token,
    body:{fileList:[query.fileID]}})).status,200);
  assert.equal((await fetch(signedAvatar.body.result.url)).status,404);
  console.log('PASS WeChat fixture, recipient scope and cross-tenant avatar isolation');

  // 6. Zero-downtime v2 release & rollback to v1 via Relay (zero vhttpd restart!)
  const fnV2 = fnV1.replace("'v1'", "'v2'").replace("ver: 'v1'", "ver: 'v2'");
  await deployTest(aliceEnvId,alicePat.body.token,fnV2);
  const call2 = await httpJson(`/v1/${aliceEnvId}/functions/todo`, {method: 'POST', token: mpLogin.body.token, body: {}});
  assert.equal(call2.status, 200);
  assert.equal(call2.body.result.ver, 'v2');
  assert.equal(call2.body.result.count, 1);

  const rollback={env_id:aliceEnvId,release_id:relV1};
  const plan=await aliceConn.ws.rpc('workbench/remote/deploy.rollback.preview',rollback);
  assert.equal(plan.status,200,JSON.stringify(plan.body));
  assert(plan.body.files>0 && plan.body.previous_release_id!==relV1);
  assert.equal((await bobConn.ws.rpc('workbench/remote/deploy.rollback.preview',rollback)).status,404);
  assert.equal((await aliceConn.ws.rpc('workbench/remote/deploy.rollback',{...rollback,expected_release_id:relV1})).status,409);
  const rb = await aliceConn.ws.rpc('workbench/remote/deploy.rollback',{...rollback,expected_release_id:plan.body.previous_release_id});
  assert.equal(rb.status, 200);
  const call3 = await httpJson(`/v1/${aliceEnvId}/functions/todo`, {method: 'POST', token: mpLogin.body.token, body: {}});
  assert.equal(call3.status, 200);
  assert.equal(call3.body.result.ver, 'v1');

  const undo={env_id:aliceEnvId,release_id:plan.body.previous_release_id,expected_release_id:relV1};
  const consoleRollback=(preview,step)=>httpJson('/api/console/rollback'+(preview?'/preview':''),{
    method:'POST',token:alice.body.token,step,body:undo
  });
  assert.equal((await consoleRollback(true)).status,200);
  assert.equal((await consoleRollback(false)).status,403);
  assert.equal((await consoleRollback(false,'a')).status,200);
  assert.equal((await consoleRollback(false,'a')).status,409);
  const {execFile}=await import('node:child_process');
  const {promisify}=await import('node:util');
  const {fileURLToPath}=await import('node:url');
  const cliRollback=async (...args)=>JSON.parse((await promisify(execFile)(process.execPath,
    [fileURLToPath(new URL('../cli/vxcloud.mjs',import.meta.url)),'rollback','--env',aliceEnvId,'--release',relV1,...args],
    {env:{VXCLOUD_TOKEN:alicePat.body.token,VXCLOUD_RELAY_URL:process.env.VXCLOUD_RELAY_URL},timeout:25000})).stdout);
  assert.equal((await cliRollback()).previous_release_id,undo.release_id);
  assert.equal((await cliRollback('--apply','--from',undo.release_id)).active_release_id,relV1);
  console.log('PASS console rollback reauthentication, stale guard and CLI recovery');

  // 7. Function logs recorded in real PGSQL & queryable via Relay
  const logs = await aliceConn.ws.rpc('workbench/remote/logs.query', {env_id: aliceEnvId});
  assert.equal(logs.status, 200);
  assert.ok(logs.body.logs.length >= 3);

  async function resource(op, fields = {}, status = 200, step = 'a') {
    const res = await httpJson('/api/console/resources/' + op, {method:'POST', token:alice.body.token, step,
      body:{env_id:aliceEnvId, ...fields}});
    assert.equal(res.status, status, op + ' ' + JSON.stringify(res.body).slice(0,300));
    return res.body;
  }
  for (const op of ['collections','documents','read','create','update','remove','files','upload','download','delete','import','export','fileImport','fileExport','backup','backups','preview','restore','discard']) {
    await resource(op, {env_id:bobEnvId, project_id:alicePrj.body.project.projectId}, 404);
  }
  for (const op of ['create','update','remove','upload','delete','import','fileImport','backup','restore','discard']) await resource(op, {}, 403, '');
  const rules={collection:'todos'};
  await resource('access',{...rules,env_id:bobEnvId},404);
  await resource('access-set',{...rules,env_id:bobEnvId,mode:'deny',revision:''},404);
  await resource('access-set',{...rules,mode:'deny',revision:''},403,'');
  const todo=body=>httpJson('/v1/'+aliceEnvId+'/functions/todo',{method:'POST',token:mpLogin.body.token,body});
  const readonly=await resource('access-set',{...rules,mode:'read',revision:''});
  assert.equal((await resource('access',{...rules,env_id:devId})).mode,'write');
  assert.equal((await todo({title:'blocked'})).status,403);
  assert.equal((await todo({})).status,200);
  await resource('access-set',{...rules,mode:'deny',revision:''},409);
  const denied=await resource('access-set',{...rules,mode:'deny',revision:readonly.revision});
  assert.equal((await todo({})).status,403);
  await resource('access-set',{...rules,mode:'write',revision:readonly.revision},409);
  assert.equal((await resource('access',rules)).mode,'deny');
  await resource('access-set',{...rules,mode:'write',revision:denied.revision});
  console.log('PASS collection rules and guarded rollback');
  await developerTest(aliceEnvId,alicePat.body.token,call1.body.result.openId);
  // 8. Concurrent Takeover control via real Relay (Bob forbidden on Alice's env; both allowed on own env)
  const tkBad = await bobConn.ws.rpc('debug/control', {action: 'start', app_id: aliceEnvId, accounts: ['op_a'], ttl_ms: 60000});
  assert.equal(tkBad.status, 403);
  const tkAlice = await aliceConn.ws.rpc('debug/control', {action: 'start', app_id: aliceEnvId, accounts: ['op_a'], ttl_ms: 60000});
  assert.equal(tkAlice.status, 200);
  assert.equal(tkAlice.body.active, true);
  const tkBob = await bobConn.ws.rpc('debug/control', {action: 'start', app_id: bobEnvId, accounts: ['op_b'], ttl_ms: 60000});
  assert.equal(tkBob.status, 200);
  assert.equal(tkBob.body.active, true);

  const todos = await resource('documents',{collection:'todos'});
  assert.equal(todos.items.length,1);
  assert.equal((await resource('documents',{env_id:devId,collection:'todos'})).items.length,0);
  const misuse = await httpJson('/v1/' + devId + '/storage/upload',{method:'POST',token:mpLogin.body.token,body:{}});
  assert.equal(misuse.status,401);
  const empty = await resource('usage',{env_id:devId});
  assert.deepEqual([empty.documents,empty.documentBytes,empty.calls,empty.files,empty.fileBytes,empty.backups,empty.functions],[0,0,0,0,0,0,0]);
  const key = {collection:'catalog', id:'same'};
  await resource('create', {...key, document:{price:10}});
  await resource('create', {...key, document:{price:20}},409);
  await resource('create', {...key, env_id:devId, document:{price:30}});
  const prod = await resource('read', key);
  assert.equal((await resource('documents',{...key,filter:{field:'_id',op:'eq',value:'same'}})).items.length,1);
  assert.equal(JSON.parse(prod.text).price,10);
  const collections = await resource('collections');
  assert.ok(collections.items.some(row=>row.collection_name==='catalog'));
  assert.equal((await resource('documents',key)).items[0].doc_id,'same');
  if (process.env.VXCLOUD_DOCUMENT_PREVIEW==='1') assert.equal(JSON.parse((await resource('documents',key)).items[0].preview).price,10);
  await resource('update',{...key, revision:prod.revision, document:{price:40}});
  await resource('remove',{...key, revision:prod.revision},409);
  const after = await resource('read', key);
  assert.equal(JSON.parse(after.text).price,40);
  await resource('remove',{...key, revision:after.revision});
  await resource('read', key,404);
  assert.equal(JSON.parse((await resource('read',{...key, env_id:devId})).text).price,30);
  for (let i = 0; i < 21; i++) {
    await resource('create',{collection:'pages',id:'item'+String(i).padStart(2,'0'),document:{i}});
  }
  const firstPage = await resource('documents',{collection:'pages'});
  assert.equal(firstPage.items.length,20);
  const lastPage = await resource('documents',{collection:'pages',after:firstPage.next});
  assert.deepEqual(lastPage.items.map(item=>item.doc_id),['item20']);
  assert.equal(lastPage.next,'');
  const file = {path:'docs/你好.txt',base64:Buffer.from('cloud').toString('base64')};
  await resource('upload', {...file,path:'../bad'},400);
  const uploaded = await resource('upload',file);
  await resource('upload',file,409);
  const listing = await resource('files');
  const row = listing.items[0];
  assert.equal(row.fileID,uploaded.fileID);
  assert.equal(row.path,file.path);
  assert.equal(row.object_key,undefined);
  assert.equal((await resource('files',{env_id:devId})).items.length,0);
  await resource('upload',{...file,env_id:devId});
  await resource('download',{...row,env_id:devId},404);
  await resource('delete',{...row,env_id:devId},404);
  await resource('delete',{...row,revision:'stale'},409);
  const link = await resource('download', row);
  const download = await fetch(link.url);
  assert.equal(await download.text(),'cloud');
  assert.equal((await fetch(link.url.replace(aliceEnvId,devId))).status,404);
  await resource('delete',row);
  assert.equal((await fetch(link.url)).status,404);
  assert.equal((await resource('files',{env_id:devId})).items.length,1);
  const mpFile = await httpJson('/v1/' + aliceEnvId + '/storage/upload', {
    method:'POST',token:mpLogin.body.token,body:{cloudPath:'user.txt',base64:file.base64},
  });
  assert.equal(mpFile.status,200,JSON.stringify(mpFile.body));
  const userRow = (await resource('files')).items[0];
  assert.equal(userRow.fileID,mpFile.body.fileID);
  assert.equal(userRow.owner,call1.body.result.openId);
  const signed = await resource('download',userRow);
  assert.equal(await (await fetch(signed.url)).text(),'cloud');
  const full=await invokeWechat(mpLogin.body.token,{$url:'fill'});
  assert.equal(full.status,429,JSON.stringify(full.body).slice(0,140));
  assert.equal(full.body.error.code,'STORAGE_CAPACITY_EXCEEDED');
  assert.equal((await resource('files')).items.length,1);
  console.log('PASS storage hard limit, refused object unpublished');
  const set = {collection:'batch'};
  const entries = [{_id:'a',meta:{price:15},ok:true},{_id:'b',meta:{price:3},ok:false}];
  assert.equal((await resource('import',{...set,rows:entries})).imported,2);
  await resource('import',{...set,rows:[{_id:'rollback'},entries[0]]},409);
  await resource('read',{...set,id:'rollback'},404);
  const filter = {field:'meta.price',op:'gte',value:10};
  assert.deepEqual((await resource('documents',{...set,filter})).items.map(x=>x.doc_id),['a']);
  assert.deepEqual(JSON.parse((await resource('export',{...set,filter})).items[0].text),entries[0]);
  assert.equal((await resource('export',{...set,env_id:devId})).items.length,0);
  await resource('documents',{...set,filter:{...filter,field:'x;bad'}},400);
  for (const [field,op,value,expected] of [
    ['meta.price','lt',10,['b']],['ok','eq',false,['b']],['meta.price','neq',3,['a']],
    ['meta.price','exists',true,['a','b']],['absent','exists',false,['a','b']],
  ]) {
    const found = await resource('documents',{...set,filter:{field,op,value}});
    assert.deepEqual(found.items.map(x=>x.doc_id),expected,field + ':' + op);
  }
  const snap = await resource('backup');
  assert.equal(snap.files,1);
  assert.equal((await resource('backups')).items[0].id,snap.id);
  const target = {id:snap.id};
  await resource('preview',{...target,env_id:devId},404);
  const before = await resource('preview',target);
  assert.equal(before.missing,0);
  await resource('delete',userRow);
  const docKey = {...set,id:'a'};
  const revision = (await resource('read',docKey)).revision;
  await resource('update',{...docKey,revision,document:{changed:true}});
  await resource('restore',{...target,token:before.token,mode:'replace'},409);
  const delta = await resource('preview',target);
  assert.equal(delta.missing,1);
  assert.equal(delta.conflicts,1);
  assert.equal((await resource('restore',{...target,token:delta.token,mode:'missing'})).restored,1);
  const restored = (await resource('files')).items[0];
  assert.equal(restored.fileID,userRow.fileID);
  assert.equal(restored.owner,userRow.owner);
  assert.equal(await (await fetch((await resource('download',restored)).url)).text(),'cloud');
  assert.equal(JSON.parse((await resource('read',docKey)).text).changed,true);
  const replace = await resource('preview',target);
  await resource('restore',{...target,token:replace.token,mode:'replace'});
  assert.deepEqual(JSON.parse((await resource('read',docKey)).text),entries[0]);
  // Corrupt only a disposable fixture in the shell harness's private temp root.
  if (process.env.VXCLOUD_DATA_ROOT?.startsWith('/tmp/vxcloud-e2e.')) {
    const folder = path.join(process.env.VXCLOUD_DATA_ROOT,'backups',alicePrj.body.project.projectId,aliceEnvId,snap.id);
    const manifest = JSON.parse(JSON.parse(fs.readFileSync(path.join(folder,'manifest.json'),'utf8')).text);
    fs.writeFileSync(path.join(folder,manifest.files[0].hash),'invalid');
    await resource('preview',target,409);
    assert.equal(await (await fetch((await resource('download',restored)).url)).text(),'cloud');
  }
  await resource('discard',target);
  assert.equal((await resource('backups')).items.length,0);
  console.log('PASS bulk rollback, field search, backup permissions and restore');
  await resource('delete',restored);
  assert.equal((await resource('files')).items.length,0);
  const batchFiles = [file,{path:'assets/a.bin',base64:'AP8='}];
  await resource('fileImport',{rows:batchFiles});
  const exported = await resource('fileExport');
  assert.deepEqual(exported.items.sort((a,b)=>a.path.localeCompare(b.path)),batchFiles.slice().reverse());
  const objectRoot = path.join(process.env.VXCLOUD_DATA_ROOT,'storage',aliceEnvId,'objects');
  const objectsBefore = fs.readdirSync(objectRoot).sort();
  await resource('fileImport',{rows:[{...file,path:'new.txt'},file]},409);
  assert.deepEqual(fs.readdirSync(objectRoot).sort(),objectsBefore);
  assert.equal((await resource('files')).items.length,2);
  const original = await resource('backup');
  const previousRow = (await resource('files')).items.find(x=>x.path===file.path);
  await resource('delete',previousRow);
  await resource('upload',{...file,base64:'Yg=='});
  const pending = await resource('preview',{id:original.id});
  assert.equal(pending.conflicts,1);
  await resource('restore',{id:original.id,token:pending.token,mode:'replace'});
  assert.equal((await resource('fileExport')).items.find(x=>x.path===file.path).base64,file.base64);
  console.log('PASS resource management, tenant and environment partitions, revision checks and signed downloads');

  for (const op of ['audit','usage','policy','policy-set']) await resource(op,{env_id:bobEnvId},404);
  await resource('policy-set',{},403,'');
  assert.equal((await resource('policy')).intervalHours,0);
  const rule = {intervalHours:24,keepCount:1,keepDays:7};
  await resource('policy-set',{...rule,keepCount:0},400);
  const totals = await resource('usage');
  assert.equal(totals.files,2);
  assert.equal(totals.fileBytes,7);
  assert.equal(totals.documents,24);
  assert.equal(totals.functions,1);
  assert.ok(totals.releases >= 2 && totals.codeBytes > 0);
  assert.ok(totals.documentBytes > 0 && totals.calls >= 3);
  const devTotals = await resource('usage',{env_id:devId});
  assert.equal(devTotals.files,1);
  assert.equal(devTotals.documents,1);
  const audit = await resource('audit',{channel:'console'});
  assert.equal(audit.items.length,20);
  assert.ok(audit.items.some(x=>x.outcome==='failed'));
  assert.ok(audit.items.every(x=>x.channel==='console' && x.actor_id===alice.body.user.userId));
  assert.ok(!JSON.stringify(audit).includes(file.base64));
  const older = await resource('audit',{channel:'console',before:audit.next});
  assert.ok(older.items.length && !older.items.some(e=>audit.items.some(prev=>prev.event_id===e.event_id)));
  const relayAudit = (await resource('audit',{channel:'relay'})).items;
  assert.equal(relayAudit.filter(x=>x.action==='debug.write' && x.target==='transaction.commit' && x.outcome==='ok').length,1);
  assert.ok(relayAudit.some(x=>x.action==='debug.write' && x.target==='uploadFile' && x.outcome==='ok'));
  assert.ok(relayAudit.some(x=>x.action==='deploy'));
  const waitForJob = async previous => {
    // Leave room for scheduler dispatch under concurrent Relay and database load.
    const deadline=Date.now()+60000;
    let status;
    while(Date.now()<deadline){
      await new Promise(resolve=>setTimeout(resolve,500));
      status = await resource('policy');
      assert.ok(!status.error,JSON.stringify(status));
      if (status.lastSuccess > previous && !status.running) return status;
    }
    throw Error('backup job did not run: '+JSON.stringify(status));
  };
  const manual = await resource('backup',{scheduledFor:42});
  assert.equal(manual.automatic,false);
  await resource('policy-set',rule);
  const ran = await waitForJob(0);
  assert.ok(ran.next > ran.lastSuccess);
  const firstAuto = (await resource('backups')).items.find(x=>x.automatic);
  assert.ok(firstAuto);
  await resource('policy-set',{...rule,intervalHours:6});
  await waitForJob(ran.lastSuccess);
  const kept = (await resource('backups')).items;
  assert.equal(kept.filter(x=>x.automatic).length,1);
  assert.ok(!kept.some(x=>x.id===firstAuto.id));
  assert.ok(kept.some(x=>x.id===manual.id));
  assert.ok((await resource('audit',{channel:'scheduler'})).items.some(x=>x.action==='backup.prune'));
  assert.equal((await resource('policy-set',{...rule,intervalHours:0})).next,0);
  assert.equal((await resource('usage')).automatic,1);
  console.log('PASS automatic backup, retention, audit and environment usage');

  await taskTest({httpJson,alice,bob,aliceEnvId,bobEnvId,devId,aliceConn,bobConn,resource});
  aliceConn.ws.close();
  bobConn.ws.close();
  if(process.env.VXCLOUD_DRILL_FILE)fs.writeFileSync(process.env.VXCLOUD_DRILL_FILE,
    JSON.stringify({env:aliceEnvId,token:mpLogin.body.token,foreign:bobEnvId}),{flag:'wx',mode:0o600});
  console.log('REAL VHTTPD + VJSX + PGSQL + MULTI-SESSION RELAY E2E PASSED!');
}

main().catch(err => {
  console.error('E2E FAILED:', err);
  process.exit(1);
});
