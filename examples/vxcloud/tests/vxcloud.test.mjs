import {debugGrant} from '../lib/debug-resources.mjs';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {createVxCloudApp} from '../app.mts';
import {readPlatformConfig} from '../lib/config.mjs';
import {decryptSecret, encryptSecret} from '../lib/crypto.mjs';

// Minimal in-memory PostgreSQL adapter for unit/integration verification without external PG server.
function createMockPgDb() {
  const tables = {
    wcp_invite_codes: new Map(),
    links:new Map(), labels:new Map(),
    wcp_users: new Map(),
    wcp_console_sessions: new Map(),
    wcp_access_tokens: new Map(),
    wcp_projects: new Map(),
    wcp_envs: new Map(),
    wcp_env_vars: new Map(),
    wcp_releases: new Map(),
    wcp_function_logs: [],
    wcf_users: new Map(),
    wcf_sessions: new Map(),
    wcf_documents: new Map(),
    wcf_files: new Map(),
  };

  async function run(sql, params = []) {
    const q = sql.replace(/\s+/g, ' ').trim();
    if (q.startsWith('SET TRANSACTION ISOLATION')) return {rows: [], affectedRows: 0};

    if (q.startsWith('INSERT INTO wcp_operation_audit') || q.startsWith('UPDATE wcp_operation_audit')) return {affectedRows:1};
    if (q.startsWith('INSERT INTO wcp_invite_codes')) {
      tables.wcp_invite_codes.set(params[0], {
        code: params[0], max_uses: Number(params[1]), used_count: 0,
        note: params[2], expires_ms: Number(params[3]), created_ms: Number(params[4]),
      });
      return {rows: [], affectedRows: 1};
    }
    if (q.startsWith('SELECT code, max_uses, used_count, expires_ms FROM wcp_invite_codes')) {
      const r = tables.wcp_invite_codes.get(params[0]);
      return {rows: r ? [r] : []};
    }
    if (q.startsWith('UPDATE wcp_invite_codes SET used_count = used_count + 1')) {
      const r = tables.wcp_invite_codes.get(params[0]);
      if (r) r.used_count += 1;
      return {rows: [], affectedRows: r ? 1 : 0};
    }
    if(q.startsWith('CREATE TABLE IF NOT EXISTS wcp_vman'))return {rows:[]}
    if(q.startsWith('INSERT INTO wcp_vman_links')){
      tables.links.set(params[0],params[1]);return {rows:[]}
    }
    if(q.startsWith('INSERT INTO wcp_vman_accounts')){
      tables.labels.set(params[0],{account_label:params[1],binding_id:params[2]});return {rows:[]}
    }
    if(q.startsWith('SELECT user_id FROM wcp_vman_links'))return {rows:tables.links.has(params[0])?[{user_id:tables.links.get(params[0])}]:[]}
    if(q.startsWith('SELECT subject_hash FROM wcp_vman_links'))return {rows:[...tables.links].filter(x=>x[1]===params[0]).map(x=>({subject_hash:x[0]}))}
    if(q.startsWith('SELECT account_label'))return {rows:[tables.labels.get(params[0])]}
    if(q.startsWith('SELECT user_id,email,display_name,role,status FROM wcp_users')||q.startsWith('SELECT user_id FROM wcp_users WHERE user_id'))return {rows:[tables.wcp_users.get(params[0])]}
    if (q.startsWith('SELECT user_id, email, display_name FROM wcp_users WHERE user_id = $1')) {
      const u = tables.wcp_users.get(params[0]);
      return {rows: u ? [u] : []};
    }
    if (q.startsWith('INSERT INTO wcp_users')) {
      tables.wcp_users.set(params[0], {
        user_id: params[0], email: null, display_name: params[1],role:params[2],
        invite_code: params[3],status:params[4],created_ms:Number(params[5]),
      });
      return {rows: [], affectedRows: 1};
    }
    if (q.startsWith('INSERT INTO wcp_console_sessions')) {
      tables.wcp_console_sessions.set(params[0], {
        token_hash: params[0], user_id: params[1], expires_ms: Number(params[2]), created_ms: Number(params[3]),
      });
      return {rows: [], affectedRows: 1};
    }
    if (q.includes('FROM wcp_console_sessions s JOIN wcp_users u')) {
      const s = tables.wcp_console_sessions.get(params[0]);
      if (!s || s.expires_ms <= Number(params[1])) return {rows: []};
      const u = tables.wcp_users.get(s.user_id);
      return {rows: u ? [u] : []};
    }
    if (q.startsWith('INSERT INTO wcp_access_tokens')) {
      tables.wcp_access_tokens.set(params[0], {
        token_id: params[0], token_hash: params[1], user_id: params[2],
        name: params[3], scopes: params[4], expires_ms: Number(params[5]),
        revoked_ms: 0, last_used_ms: 0, created_ms: Number(params[6]),
      });
      return {rows: [], affectedRows: 1};
    }
    if (q.startsWith('SELECT token_id, name, scopes')) {
      const rows = Array.from(tables.wcp_access_tokens.values()).filter(t => t.user_id === params[0]);
      return {rows};
    }
    if (q.startsWith('UPDATE wcp_access_tokens SET revoked_ms')) {
      const t = tables.wcp_access_tokens.get(params[1]);
      if (t && t.user_id === params[2] && t.revoked_ms === 0) { t.revoked_ms = Number(params[0]); return {rows: [], affectedRows: 1}; }
      return {rows: [], affectedRows: 0};
    }
    if (q.startsWith('UPDATE wcp_access_tokens SET last_used_ms')) {
      const t = tables.wcp_access_tokens.get(params[1]);
      if (t) t.last_used_ms = Number(params[0]);
      return {rows: [], affectedRows: t ? 1 : 0};
    }
    if (q.includes('FROM wcp_access_tokens t JOIN wcp_users u')) {
      const t = Array.from(tables.wcp_access_tokens.values()).find(x => x.token_hash === params[0]);
      if (!t) return {rows: []};
      const u = tables.wcp_users.get(t.user_id);
      return {rows: u ? [{...t, email: u.email, display_name: u.display_name, status: u.status}] : []};
    }
    if (q.startsWith('INSERT INTO wcp_projects')) {
      tables.wcp_projects.set(params[0], {
        project_id: params[0], owner_user_id: params[1], name: params[2], description: params[3], created_ms: Number(params[4]),
      });
      return {rows: [], affectedRows: 1};
    }
    if (q.startsWith('SELECT project_id, name, description, created_ms FROM wcp_projects')) {
      return {rows: Array.from(tables.wcp_projects.values()).filter(p => p.owner_user_id === params[0])};
    }
    if (q.startsWith('SELECT project_id, name FROM wcp_projects WHERE project_id = $1 AND owner_user_id = $2')) {
      const p = tables.wcp_projects.get(params[0]);
      return {rows: p && p.owner_user_id === params[1] ? [p] : []};
    }
    if (q.startsWith('INSERT INTO wcp_envs')) {
      for (const e of tables.wcp_envs.values()) {
        if (e.project_id === params[1] && e.name === params[2]) throw new Error('duplicate key value violates unique constraint');
      }
      tables.wcp_envs.set(params[0], {
        env_id: params[0], project_id: params[1], name: params[2], wx_app_id: params[3],
        wx_app_secret_enc: params[4], active_release_id: '', status: 'active', config_json: '{}',
        created_ms: Number(params[5]), updated_ms: Number(params[6]),
      });
      return {rows: [], affectedRows: 1};
    }
    if (q.includes('FROM wcp_envs e JOIN wcp_projects p ON p.project_id = e.project_id WHERE p.owner_user_id = $1')) {
      const rows = [];
      for (const e of tables.wcp_envs.values()) {
        const p = tables.wcp_projects.get(e.project_id);
        if (p && p.owner_user_id === params[0]) rows.push({...e, project_name: p.name, env_name: e.name});
      }
      return {rows};
    }
    if (q.includes('FROM wcp_envs e JOIN wcp_projects p ON p.project_id = e.project_id WHERE e.env_id = $1 AND p.owner_user_id = $2')) {
      const e = tables.wcp_envs.get(params[0]);
      const p = e && tables.wcp_projects.get(e.project_id);
      if (e && p && p.owner_user_id === params[1]) return {rows: [{...e, project_name: p.name, owner_user_id: p.owner_user_id, env_name: e.name}]};
      return {rows: []};
    }
    if (q.includes('FROM wcp_envs e WHERE e.env_id = $1')) {
      const e = tables.wcp_envs.get(params[0]);
      return {rows: e ? [{...e, env_name: e.name}] : []};
    }
    if (q.startsWith('UPDATE wcp_envs SET wx_app_id')) {
      const e = tables.wcp_envs.get(params[3]);
      if (e) { e.wx_app_id = params[0]; e.wx_app_secret_enc = params[1]; e.updated_ms = Number(params[2]); }
      return {rows: [], affectedRows: e ? 1 : 0};
    }
    if (q.startsWith('SELECT collection_name,access_mode,revision FROM wcp_collection_access')) return {rows:[]};
    if (q.startsWith('SELECT active_release_id FROM wcp_envs')) {
      return {rows: [tables.wcp_envs.get(params[0])]};
    }
    if (q.startsWith('UPDATE wcp_envs SET active_release_id')) {
      const e = tables.wcp_envs.get(params[2]);
      if (params.length===5 && (e?.project_id!==params[3] || e.active_release_id!==params[4])) return {rows:[]};
      if (params.length === 4 && e?.active_release_id !== params[3]) return {affectedRows: 0};
      if (e) { e.active_release_id = params[0]; e.updated_ms = Number(params[1]); }
      return {rows: params.length===5&&e?[e]:[], affectedRows: e ? 1 : 0};
    }
    if (q.startsWith('UPDATE wcp_envs SET updated_ms')) {
      const e = tables.wcp_envs.get(params[1]);
      if (e) { e.updated_ms = Number(params[0]); }
      return {rows: [], affectedRows: e ? 1 : 0};
    }
    if (q.startsWith('SELECT var_key, value_enc, is_secret, updated_ms FROM wcp_env_vars')) {
      return {rows: Array.from(tables.wcp_env_vars.values()).filter(v => v.env_id === params[0])};
    }
    if (q.startsWith('SELECT var_key, value_enc FROM wcp_env_vars')) {
      return {rows: Array.from(tables.wcp_env_vars.values()).filter(v => v.env_id === params[0])};
    }
    if (q.startsWith('INSERT INTO wcp_env_vars')) {
      tables.wcp_env_vars.set(`${params[0]}:${params[1]}`, {
        env_id: params[0], var_key: params[1], value_enc: params[2], is_secret: params[3] === 'true', updated_ms: Number(params[4]),
      });
      return {rows: [], affectedRows: 1};
    }
    if (q.startsWith('DELETE FROM wcp_env_vars')) {
      tables.wcp_env_vars.delete(`${params[0]}:${params[1]}`);
      return {rows: [], affectedRows: 1};
    }
    if (q.startsWith('INSERT INTO wcp_releases')) {
      tables.wcp_releases.set(params[0], {
        release_id: params[0], env_id: params[1], artifact_sha256: params[2],
        manifest_json: params[3], note: params[4], status: 'ready', deployed_by: params[5], created_ms: Number(params[6]),
      });
      return {rows: [], affectedRows: 1};
    }
    if (q.startsWith('SELECT manifest_json FROM wcp_releases')) {
      const r = tables.wcp_releases.get(params[0]);
      return {rows: r && r.env_id === params[1] ? [r] : []};
    }
    if (q.startsWith('SELECT artifact_sha256,manifest_json FROM wcp_releases')) {
      const r = tables.wcp_releases.get(params[0]);
      return {rows: r && r.env_id === params[1] ? [r] : []};
    }
    if (q.startsWith('SELECT release_id, artifact_sha256')) {
      const rows = Array.from(tables.wcp_releases.values())
        .filter(r => r.env_id === params[0])
        .sort((a, b) => b.created_ms - a.created_ms)
        .slice(0, Number(params[1]));
      return {rows};
    }
    if (q.startsWith('INSERT INTO wcp_function_logs')) {
      tables.wcp_function_logs.unshift({
        log_id: params[0], env_id: params[1], function_name: params[2], request_id: params[3],
        open_id: params[4], status: Number(params[5]), duration_ms: Number(params[6]),
        error_code: params[7], message: params[8], created_ms: Number(params[9]),
      });
      return {rows: [], affectedRows: 1};
    }
    if (q.startsWith('SELECT log_id, env_id, function_name')) {
      const rows = tables.wcp_function_logs.filter(l => l.env_id === params[0]);
      return {rows};
    }
    if (q.startsWith('INSERT INTO wcf_users')) {
      if (!tables.wcf_users.has(params[0])) {
        tables.wcf_users.set(params[0], {user_id: params[0], app_id: params[1], open_id: params[2], union_id: params[3], display_name: params[4]});
      }
      return {rows: [], affectedRows: 1};
    }
    if (q.startsWith('INSERT INTO wcf_sessions')) {
      tables.wcf_sessions.set(params[0], {
        token_hash: params[0], app_id: params[1], user_id: params[2], open_id: params[3], union_id: params[4], expires_ms: Number(params[5]),
      });
      return {rows: [], affectedRows: 1};
    }
    if (q.startsWith('SELECT user_id, open_id, union_id FROM wcf_sessions')) {
      const s = tables.wcf_sessions.get(params[0]);
      if (s && s.app_id === params[1] && s.expires_ms > Number(params[2])) return {rows: [s]};
      return {rows: []};
    }
    if (q.startsWith('INSERT INTO wcf_documents')) {
      const key = `${params[0]}:${params[1]}:${params[2]}:${params[3]}`;
      tables.wcf_documents.set(key, {app_id: params[0], env_id: params[1], collection_name: params[2], doc_id: params[3], body: params[4]});
      return {rows: [], affectedRows: 1};
    }
    if (q.startsWith('SELECT body::text AS document FROM wcf_documents')) {
      const rows = [];
      for (const doc of tables.wcf_documents.values()) {
        if (doc.app_id === params[0] && doc.env_id === params[1] && doc.collection_name === params[2]) {
          if (q.includes('doc_id = $4') && doc.doc_id !== params[3]) continue;
          rows.push({document: doc.body});
        }
      }
      return {rows};
    }
    throw new Error('Unhandled SQL in mock PG: ' + q);
  }

  const db = {
    query: (sql, params) => run(sql, params),
    execute: (sql, params) => run(sql, params),
    transaction: async fn => fn(db),
  };
  return db;
}

function makeCtx(db, method, reqPath, {body, headers = {}, moduleRoot = '.'} = {}) {
  const resHeaders = {};
  return {
    method,
    path: reqPath,
    headers,
    query: {},
    bodyText: () => (body === undefined ? '' : typeof body === 'string' ? body : JSON.stringify(body)),
    header: (k, v) => { if (v === undefined) return headers[k.toLowerCase()] || ''; resHeaders[k.toLowerCase()] = v; },
    setHeader: (k, v) => { resHeaders[k.toLowerCase()] = v; },
    json: (obj, status = 200) => ({status, headers: resHeaders, body: obj}),
    text: (txt, status = 200) => ({status, headers: resHeaders, body: txt}),
    runtime: {db, requestId: 'req-test', laneId: 'lane-0', moduleRoot},
  };
}

async function runTests() {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'vxcloud-test-'));
  const previousFetch=globalThis.fetch,oldKey=process.env.VMAN_CLOUD
  try {
    const config = readPlatformConfig({
      VXCLOUD_MASTER_KEY: 'test-master-key-at-least-32-chars-long',
      VXCLOUD_DATA_ROOT: tmpDir,
      VXCLOUD_PUBLIC_BASE_URL: 'https://vxcloud.example.com',
      VXCLOUD_ADMIN_TOKEN: 'admin-super-secret',
      VXCLOUD_PASSWORD_ITERATIONS: '1000',
    });

    // 1. Secret encryption roundtrip & tamper detection
    const enc = encryptSecret('wx_secret_123', config.masterKey, 'env:e1:wx_secret');
    assert.equal(decryptSecret(enc, config.masterKey, 'env:e1:wx_secret'), 'wx_secret_123');
    assert.throws(() => decryptSecret(enc, config.masterKey, 'env:e2:wx_secret'));

    const db = createMockPgDb();
    const app = createVxCloudApp(config, {
      exchangeCode: async (code, appId) => ({openid: `openid_${appId}_${code}`, session_key: 'sk', unionid: ''}),
    });

    // 2. Admin creates invite code, two tenants register
    const inv = await app(makeCtx(db, 'POST', '/api/admin/invites', {
      headers: {authorization: 'Bearer admin-super-secret'},
      body: {code: 'BETA-2026', maxUses: 2},
    }));
    assert.equal(inv.status, 201);

    const refused = await app(makeCtx(db, 'POST', '/api/console/register', {
      body: {email:'alice@example.com',password:'password123',inviteCode:'BETA-2026'},
    }));
    assert.equal(refused.status,410)
    assert.equal((await app(makeCtx(db,'POST','/api/console/login',{body:{}}))).status,410)
    process.env.VMAN_CLOUD='f'.repeat(64)
    const headers={origin:'https://cloud.vman.pub','x-vxcloud-session':'new'}
    globalThis.fetch=async(url,request)=>{
      assert.equal(url,'http://127.0.0.1:19887/internal/exchange')
      const {code}=JSON.parse(request.body)
      return {ok:true,json:async()=>({credential:code,account:code.slice(0,24)})}
    }
    const grant=(id,mode='activate',browser=false)=>app(makeCtx(db,'POST','/api/console/vman',{
      headers:browser?headers:{origin:headers.origin},
      body:{mode,code:id.repeat(64),verifier:'d'.repeat(64),accepted:true,inviteCode:'BETA-2026'}
    }))
    const aliceReg=await grant('a')
    const bobReg=await grant('b')
    assert.equal(aliceReg.status,200,JSON.stringify(aliceReg.body.error))
    assert.equal(bobReg.status,200)
    assert.equal(aliceReg.body.user.email,null)
    assert.equal((await grant('a')).status,409)
    const browserLogin=await grant('a','login',true)
    assert.equal(browserLogin.status,200);
    assert.ok(!browserLogin.body.token && browserLogin.body.session);
    assert.match(browserLogin.headers['set-cookie'], /^__Secure-vxcloud_console=vxvm_[a-f0-9]{56}; Path=\/api\/console\/; HttpOnly; SameSite=Strict; Max-Age=28800; Secure$/);
    const cookie = browserLogin.headers['set-cookie'].split(';')[0];
    const restore=()=>app(makeCtx(db,'POST','/api/console/session',{headers:{...headers,cookie}}));
    assert.equal((await restore()).body.session,browserLogin.body.session);
    assert.equal((await app(makeCtx(db,'GET','/api/console/me',{headers:{cookie}}))).status,401);
    const savedNow = Date.now;
    try {
      Date.now=()=>savedNow()+28801*1000;
      assert.equal((await restore()).body.session,null);
    } finally { Date.now=savedNow; }

    // 3rd registration must fail (invite exhausted)
    const carolReg=await grant('c')
    assert.equal(carolReg.status, 403);

    // 3. Alice & Bob create projects, environments, and PAT tokens
    const stepHeaders=id=>({'x-vman-code':id.repeat(64),'x-vman-verifier':'d'.repeat(64)})
    for(const path of ['tokens','tokens/revoke','envs','envs/credentials','functions/publish','functions/invoke']){
      for(const wrong of [false,true]){
        const refused=await app(makeCtx(db,'POST','/api/console/'+path,{headers:{authorization:'Bearer '+aliceReg.body.token,...(wrong?stepHeaders('b'):{})},body:{}}))
        assert.equal(refused.body.error.code,wrong?'IDENTITY_MISMATCH':'STEPUP_REQUIRED')
      }
    }
    const alicePrj = await app(makeCtx(db, 'POST', '/api/console/projects', {
      headers: {authorization: 'Bearer ' + aliceReg.body.token}, body: {name: 'Alice Shop'},
    }));
    const aliceEnv = await app(makeCtx(db, 'POST', '/api/console/envs', {
      headers: {...stepHeaders('a'),authorization: 'Bearer ' + aliceReg.body.token},
      body: {projectId: alicePrj.body.project.projectId, name: 'prod', wxAppId: 'wx_alice', wxAppSecret: 'sec_alice'},
    }));
    const alicePat = await app(makeCtx(db, 'POST', '/api/console/tokens', {
      headers: {...stepHeaders('a'),authorization: 'Bearer ' + aliceReg.body.token}, body: {name: 'alice-mac'},
    }));

    const bobPrj = await app(makeCtx(db, 'POST', '/api/console/projects', {
      headers: {authorization: 'Bearer ' + bobReg.body.token}, body: {name: 'Bob App'},
    }));
    const bobEnv = await app(makeCtx(db, 'POST', '/api/console/envs', {
      headers: {...stepHeaders('b'),authorization: 'Bearer ' + bobReg.body.token},
      body: {projectId: bobPrj.body.project.projectId, name: 'prod', wxAppId: 'wx_bob', wxAppSecret: 'sec_bob'},
    }));
    const bobPat = await app(makeCtx(db, 'POST', '/api/console/tokens', {
      headers: {...stepHeaders('b'),authorization: 'Bearer ' + bobReg.body.token}, body: {name: 'bob-mac'},
    }));

    const aliceEnvId = aliceEnv.body.environment.envId;
    const bobEnvId = bobEnv.body.environment.envId;

    // 4. Relay dynamic authentication callback
    const authOk = await app(makeCtx(db, 'POST', '/relay/auth', {
      headers: {'x-vhttpd-relay-internal': '1'},
      body: {token: alicePat.body.token},
    }));
    assert.equal(authOk.status, 200);
    assert.equal(authOk.body.ok, true);
    assert.equal(authOk.body.principal_id, aliceReg.body.user.userId);

    const authBad = await app(makeCtx(db, 'POST', '/relay/auth', {
      headers: {'x-vhttpd-relay-internal': '1'},
      body: {token: 'invalid-pat'},
    }));
    assert.equal(authBad.status, 401);

    const aliceRelayHeaders = {
      'x-vhttpd-relay-internal': '1',
      'x-vhttpd-relay-principal': aliceReg.body.user.userId,
      'x-vhttpd-relay-scopes': 'envs,deploy,rollback,vars,logs,takeover',
    };
    const bobRelayHeaders = {
      'x-vhttpd-relay-internal': '1',
      'x-vhttpd-relay-principal': bobReg.body.user.userId,
      'x-vhttpd-relay-scopes': 'envs,deploy,rollback,vars,logs,takeover',
    };

    // 5. Workbench capabilities & env discovery
    const caps = await app(makeCtx(db, 'POST', '/workbench/remote/capabilities', {headers: aliceRelayHeaders}));
    assert.equal(caps.status, 200);
    assert.equal(caps.body.mode, 'managed_env');
    assert.equal(caps.body.deploy_kind, 'directory_bundle');

    const envsResp = await app(makeCtx(db, 'POST', '/workbench/remote/envs.list', {headers: aliceRelayHeaders}));
    assert.equal(envsResp.body.environments.length, 1);
    assert.equal(envsResp.body.environments[0].env_id, aliceEnvId);

    const ticket = debugGrant(config,{envId:aliceEnvId,projectId:alicePrj.body.project.projectId},
      {OPENID:'alice',APPID:'wx_alice',UNIONID:''},'request-one');
    const proxyCall = (headers,overrides={}) => app(makeCtx(db,'POST','/workbench/remote/debug.resource',{
      headers,body:{env_id:aliceEnvId,grant:ticket,operation:{type:'database',steps:[['collection','users'],['query',''] ]},...overrides}
    }));
    assert.equal((await proxyCall(aliceRelayHeaders,{grant:ticket+'0'})).status,403);
    assert.equal((await proxyCall(aliceRelayHeaders,{env_id:'env_elsewhere'})).status,403);
    assert.equal((await proxyCall(bobRelayHeaders)).status,404);
    assert.equal((await proxyCall({...aliceRelayHeaders,'x-vhttpd-relay-scopes':'logs'})).status,403);
    assert.equal((await proxyCall(aliceRelayHeaders)).status,400);

    // 6. Cross-tenant authorization check: Bob cannot deploy or takeover Alice's env
    const bobCrossDeploy = await app(makeCtx(db, 'POST', '/workbench/remote/deploy.prepare', {
      headers: bobRelayHeaders,
      body: {env_id: aliceEnvId, files: [{path: 'cloudfunctions/ping/index.js', data_base64: Buffer.from('exports.main=()=>1').toString('base64')}]},
    }));
    assert.equal(bobCrossDeploy.status, 404);

    const bobCrossTakeover = await app(makeCtx(db, 'POST', '/relay/auth/takeover', {
      headers: bobRelayHeaders,
      body: {app_id: aliceEnvId, accounts: ['op1']},
    }));
    assert.equal(bobCrossTakeover.status, 403);

    // 7. Alice deploys v1 via Workbench Remote Relay, invokes cloud function, verifies DB isolation & zero-downtime v2 + rollback
    const fnV1 = `
const cloud = require('wx-server-sdk');
cloud.init({env: cloud.DYNAMIC_CURRENT_ENV});
const db = cloud.database();
exports.main = async event => {
  const {APPID, OPENID} = cloud.getWXContext();
  if (event.save) await db.collection('notes').add({data: {text: event.save, owner: OPENID}});
  const rows = await db.collection('notes').get();
  return {ver: 'v1', appId: APPID, openId: OPENID, greeting: process.env.GREETING || '', count: rows.data.length};
};`;
    const prep1 = await app(makeCtx(db, 'POST', '/workbench/remote/deploy.prepare', {
      headers: aliceRelayHeaders,
      body: {env_id: aliceEnvId, files: [{path: 'cloudfunctions/hello/index.js', data_base64: Buffer.from(fnV1).toString('base64')}]},
    }));
    assert.equal(prep1.status, 200);
    assert.deepEqual(prep1.body.functions, ['hello']);
    assert.equal(prep1.body.files[0].action, 'add');

    const commit1 = await app(makeCtx(db, 'POST', '/workbench/remote/deploy.commit', {
      headers: aliceRelayHeaders,
      body: {env_id: aliceEnvId, deployment_id: prep1.body.deployment_id, note: 'v1'},
    }));
    assert.equal(commit1.status, 200);
    const relV1 = commit1.body.release_id;

    // Set tenant env var via Relay
    const setVar = await app(makeCtx(db, 'POST', '/workbench/remote/vars.upsert', {
      headers: aliceRelayHeaders,
      body: {env_id: aliceEnvId, set: [{key: 'GREETING', value: 'hi-vxcloud', is_secret: false}]},
    }));
    assert.equal(setVar.status, 200);

    // Mini Program login & invoke v1
    const mpLogin = await app(makeCtx(db, 'POST', `/v1/${aliceEnvId}/auth/login`, {body: {code: 'c1'}}));
    assert.equal(mpLogin.status, 200);
    const call1 = await app(makeCtx(db, 'POST', `/v1/${aliceEnvId}/functions/hello`, {
      headers: {authorization: 'Bearer ' + mpLogin.body.token},
      body: {save: 'alice-secret-note'},
    }));
    assert.equal(call1.status, 200);
    assert.equal(call1.body.result.ver, 'v1');
    assert.equal(call1.body.result.appId, 'wx_alice');
    assert.equal(call1.body.result.greeting, 'hi-vxcloud');
    assert.equal(call1.body.result.count, 1);

    // Bob deploys same function name in his own env -> sees 0 notes (tenant DB isolation)
    const bobPrep = await app(makeCtx(db, 'POST', '/workbench/remote/deploy.prepare', {
      headers: bobRelayHeaders,
      body: {env_id: bobEnvId, files: [{path: 'cloudfunctions/hello/index.js', data_base64: Buffer.from(fnV1).toString('base64')}]},
    }));
    await app(makeCtx(db, 'POST', '/workbench/remote/deploy.commit', {
      headers: bobRelayHeaders,
      body: {env_id: bobEnvId, deployment_id: bobPrep.body.deployment_id},
    }));
    const bobMpLogin = await app(makeCtx(db, 'POST', `/v1/${bobEnvId}/auth/login`, {body: {code: 'c1'}}));
    const bobCall = await app(makeCtx(db, 'POST', `/v1/${bobEnvId}/functions/hello`, {
      headers: {authorization: 'Bearer ' + bobMpLogin.body.token},
      body: {},
    }));
    assert.equal(bobCall.status, 200);
    assert.equal(bobCall.body.result.count, 0);
    assert.equal(bobCall.body.result.greeting, '');

    // Alice deploys v2 (zero-downtime switch) then rolls back to v1
    const fnV2 = fnV1.replace("'v1'", "'v2'");
    const prep2 = await app(makeCtx(db, 'POST', '/workbench/remote/deploy.prepare', {
      headers: aliceRelayHeaders,
      body: {env_id: aliceEnvId, files: [{path: 'cloudfunctions/hello/index.js', data_base64: Buffer.from(fnV2).toString('base64')}]},
    }));
    assert.equal(prep2.body.files[0].action, 'replace');
    await app(makeCtx(db, 'POST', '/workbench/remote/deploy.commit', {
      headers: aliceRelayHeaders,
      body: {env_id: aliceEnvId, deployment_id: prep2.body.deployment_id, note: 'v2'},
    }));
    const call2 = await app(makeCtx(db, 'POST', `/v1/${aliceEnvId}/functions/hello`, {
      headers: {authorization: 'Bearer ' + mpLogin.body.token},
      body: {},
    }));
    assert.equal(call2.body.result.ver, 'v2');

    const targetFile=path.join(config.releasesRoot,aliceEnvId,relV1,'cloudfunctions/hello/index.js');
    const original=fs.readFileSync(targetFile);
    const preflight=()=>app(makeCtx(db,'POST','/workbench/remote/deploy.rollback.preview',{
      headers:aliceRelayHeaders,body:{env_id:aliceEnvId,release_id:relV1}
    }));
    fs.writeFileSync(targetFile,'tampered');
    assert.equal((await preflight()).status,409);
    fs.writeFileSync(targetFile,original);
    fs.writeFileSync(targetFile+'.extra','unlisted');
    assert.equal((await preflight()).status,409);
    fs.unlinkSync(targetFile+'.extra');
    assert.equal((await preflight()).status,200);
    const rb = await app(makeCtx(db, 'POST', '/workbench/remote/deploy.rollback', {
      headers: aliceRelayHeaders,
      body: {env_id: aliceEnvId, release_id: relV1},
    }));
    assert.equal(rb.status, 200);
    const call3 = await app(makeCtx(db, 'POST', `/v1/${aliceEnvId}/functions/hello`, {
      headers: {authorization: 'Bearer ' + mpLogin.body.token},
      body: {},
    }));
    assert.equal(call3.body.result.ver, 'v1');

    // Function logs recorded and queryable via Relay
    const logs = await app(makeCtx(db, 'POST', '/workbench/remote/logs.query', {
      headers: aliceRelayHeaders,
      body: {env_id: aliceEnvId},
    }));
    assert.equal(logs.status, 200);
    assert.ok(logs.body.logs.length >= 3);

    // Browser and Workbench operate on the same immutable releases.
    const web = (op, data) => app(makeCtx(db, 'POST', '/api/console/functions/' + op, {
      headers: {...stepHeaders('a'), authorization: 'Bearer ' + aliceReg.body.token},
      body: {env_id: aliceEnvId, release_id: relV1, name: 'hello', ...data},
    }));
    for (const op of ['list', 'read', 'invoke', 'publish']) {
      assert.equal((await web(op, {env_id: bobEnvId})).status, 404);
    }
    assert.deepEqual((await web('list')).body.functions, ['hello']);
    assert.equal((await web('read')).body.source, fnV1);
    assert.equal((await web('read', {name: '../hello'})).status, 400);
    assert.equal((await web('publish', {source: 'exports.main = ('})).status, 400);
    const added = await web('publish', {name: 'echo', source: 'exports.main = e => e.OPENID'});
    assert.equal(added.status, 200, JSON.stringify(added.body));
    assert.deepEqual(added.body.functions, ['echo', 'hello']);
    const current = {release_id: added.body.release_id};
    assert.equal((await web('read', current)).body.source, fnV1);
    assert.equal((await web('publish', {source: fnV1})).status, 409);
    assert.equal((await web('invoke', {event: {}})).status, 409);
    assert.equal((await web('invoke', {...current, event: []})).status, 400);
    const echo = await web('invoke', {...current, name: 'echo', event: {OPENID: 'forged'}});
    assert.equal(echo.body.result, 'console:' + aliceEnvId);
    const publishFiles = changes => web('publish', {...current, changes});
    for (const path of ['../echo/index.js', '/index.js', 'lib/../../a.js', 'a\\b.js', '.env.js', 'node_modules/x.js', 'foo.txt']) {
      assert.equal((await publishFiles([{path, source:'42'}])).status, 400, path);
      assert.equal((await web('read', {...current, path})).status, 400, path);
    }
    for (const changes of [
      [{path:'index.js', source:null}],
      [{path:'lib/a.js', source:'{}'}, {path:'lib/a.js', source:'{}'}],
      [{path:'bad.json', source:'{'}],
      [{path:'lib/bad.js', source:'exports. ='}],
      [{path:'index.js/bad.js', source:'42'}],
    ]) assert.equal((await publishFiles(changes)).status, 400);
    const multi = await publishFiles([
      {path:'index.js', source:"exports.main = () => require('./lib/greeting')"},
      {path:'lib/greeting.js', source:"module.exports = require('../data.json').text"},
      {path:'data.json', source:'{"text":"多文件"}'},
    ]);
    assert.equal(multi.status, 200);
    current.release_id = multi.body.release_id;
    assert.equal((await web('invoke', {...current, event:{}})).body.result, '多文件');
    assert.deepEqual((await web('read', current)).body.files, ['data.json','index.js','lib/greeting.js']);
    const renamed = await publishFiles([
      {path:'lib/greeting.js', source:null},
      {path:'lib/hello.cjs', source:"module.exports = require('../data.json').text"},
      {path:'index.js', source:"exports.main = () => require('./lib/hello.cjs')"},
    ]);
    current.release_id = renamed.body.release_id;
    assert.equal((await web('read', {...current,path:'lib/greeting.js'})).status,404);
    assert.equal((await web('invoke', {...current,event:{}})).body.result,'多文件');
    assert.equal((await web('invoke', {...current,name:'echo',event:{}})).body.result,'console:' + aliceEnvId);
    const fresh = await app(makeCtx(db, 'POST', '/api/console/envs', {
      headers: {...stepHeaders('a'), authorization: 'Bearer ' + aliceReg.body.token},
      body: {projectId: alicePrj.body.project.projectId, name: 'dev'},
    }));
    const dev = {env_id: fresh.body.environment.envId, release_id: ''};
    assert.deepEqual((await web('list', dev)).body.functions, []);
    const first = await web('publish', {...dev, source: 'exports.main = e => e.name'});
    assert.equal(first.status, 200);
    dev.release_id = first.body.release_id;
    assert.equal((await web('invoke', {...dev, event: {name: '你好'}})).body.result, '你好');
    const changed = await web('publish', {...dev, source: 'exports.main = () => {throw Error("test")}'});
    dev.release_id = changed.body.release_id;
    const failed = await web('invoke', {...dev, event: {}});
    assert.equal(failed.status, 500);
    const history = await app(makeCtx(db, 'POST', '/api/console/logs', {
      headers: {authorization: 'Bearer ' + aliceReg.body.token}, body: dev,
    }));
    assert.deepEqual(history.body.logs.map(l => l.status), [500, 200]);
    assert.equal(history.body.logs[0].request_id, failed.body.requestId);
    console.log('vxcloud tests passed');
  } finally {
    globalThis.fetch=previousFetch
    if(oldKey===undefined)delete process.env.VMAN_CLOUD;else process.env.VMAN_CLOUD=oldKey
    fs.rmSync(tmpDir, {recursive: true, force: true});
  }
}

await runTests();
