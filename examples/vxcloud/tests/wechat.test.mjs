import assert from 'node:assert/strict';
import {createTenantRuntime} from '../lib/tenant-runtime.mjs';
import {createWechatGateway} from '../lib/wechat-openapi.mjs';
import {debugGrant,debugResource} from '../lib/debug-resources.mjs';
import {encryptSecret,sha256Hex} from '../lib/crypto.mjs';
import {createCloud} from '../lib/cloud/runtime.mjs';
import {proxyAdapters} from '../lib/cloud/proxy.mjs';
import {createStorageService} from '../lib/cloud/storage.mjs';

const config = {releaseCacheSize:4, masterKey:'test-only-key-test-only-key-test-only', functionTimeoutMs:5000,
  storageRoot:'/unused', publicBaseURL:'https://example.test', resultLimitBytes:1048576};
const env = {projectId:'prj_a',envId:'env_a',wxAppId:'wx_test',wxAppSecret:'one'};
const identity = {APPID:'wx_test',OPENID:'alice',UNIONID:''};
const scope = {appId:env.projectId,env:env.envId,identity,check(){},deadlineAt:Date.now()+30000,track:fn=>fn()};
const text = {openid:'alice',content:'hello',version:2,scene:1};
const method = 'security.msgSecCheck';
const json = data => ({status:200,text:async()=>JSON.stringify(data)});
const tokens = [], checks = [], audit = [];
let expire = false;
const tenant = createTenantRuntime(config,{wechatRequest:async (url,options)=>{
  const body = JSON.parse(options.body);
  assert.equal(options.redirect,'error');
  if (url === 'https://api.weixin.qq.com/cgi-bin/stable_token') {
    tokens.push(body.secret);
    return json({access_token:'token'+tokens.length,expires_in:7200});
  }
  assert.ok(!options.body.includes('secret'));
  if (expire) { expire=false; return json({errcode:42001}); }
  if (url.includes('/wxa/msg_sec_check?')) {
    checks.push([url,body]);
    return json({errcode:0,result:{suggest:'pass'},extra:'never forward'});
  }
  if (url.includes('/wxa/getwxacode?')) return {status:200,arrayBuffer:async()=>Buffer.from('ffd8ff01','hex')};
  if (url.includes('/cgi-bin/message/subscribe/send?')) return json({errcode:43101,errmsg:'private'});
  throw Error('unexpected');
}});
const call=tenant.openApiForEnvironment(env);
const pass={errCode:0,result:{suggest:'pass'}};
assert.deepEqual(await Promise.all([call(scope,method,text),call(scope,method,text)]),[pass,pass]);
assert.deepEqual(tokens,['one']);
assert.deepEqual(checks[0][1],text);
for (const patch of [{env:'env_b'},{appId:'prj_b'},{identity:{...identity,APPID:'other'}},
  {identity:{...identity,OPENID:'console:env_a'}}]) {
  await assert.rejects(call({...scope,...patch},method,text),/FORBIDDEN/);
}
for (const bad of [{...text,openid:'bob'},{...text,env:'env_b'},{...text,version:1}])
  await assert.rejects(call(scope,method,bad));
await assert.rejects(call(scope,'security.other',text));
assert.equal(checks.length,2);
const second=tenant.openApiForEnvironment({...env,envId:'env_b'});
await second({...scope,env:'env_b'},method,text);
await call(scope,method,text);
assert.ok(checks.at(-1)[0].endsWith('=token1'));
const rotated=tenant.openApiForEnvironment({...env,wxAppSecret:'two'});
await rotated(scope,method,text);
expire=true;
await rotated(scope,method,text);
assert.deepEqual(tokens,['one','one','two','two']);
const failed=createWechatGateway(env,async()=>{throw Error('url with secret');});
await assert.rejects(failed(scope,method,text),e=>e.message==='WECHAT_UNAVAILABLE');

// Drive both sides of the Relay boundary, including the grant, owner and recipient checks.
const db={
  async query(sql,params){
    if (sql.includes('FROM wcp_envs')) {
      assert.deepEqual(params,['env_a','developer']);
      return {rows:[{status:'active',env_id:'env_a',project_id:'prj_a',wx_app_id:'wx_test',
        wx_app_secret_enc:encryptSecret('one',config.masterKey,'env:env_a:wx_secret')}]};
    }
    assert.ok(sql.includes('FROM wcf_users'));
    return {rows:params[0]===sha256Hex('prj_a:env_a:bob') && params[1]==='prj_a' && params[2]==='bob' ? [{}] : []};
  },
  async execute(sql,params){audit.push(params);}
};
const ctx={runtime:{db,requestId:'relay'},json:data=>data};
const grant=debugGrant(config,env,identity,'req');
const relay=async (operation,env_id='env_a')=>(await debugResource(ctx,config,tenant,'developer',{env_id,grant,operation})).result;
await assert.rejects(relay({},'env_b'),/DEBUG_GRANT_INVALID/);
await assert.rejects(relay({type:'openapi',method:'constructor.constructor',input:{}}));
const client=createCloud({...scope,...proxyAdapters(relay)});
client.init();
assert.deepEqual(await client.openapi.security.msgSecCheck(text),pass);
assert.equal((await client.openapi.wxacode.get({path:'pages/index/index'})).buffer.toString('hex'),'ffd8ff01');
const sub={touser:'bob',templateId:'test',data:{thing1:{value:'hello'}}};
await assert.rejects(client.openapi.subscribeMessage.send(sub),e=>e.errCode===43101);
await assert.rejects(client.openapi.subscribeMessage.send({...sub,touser:'outsider'}),/FORBIDDEN/);
assert.ok(!JSON.stringify(audit).includes('hello'));
assert.equal(audit.filter(params=>params[0]==='failed').length,2);
assert.equal(await client.getProfileAvatarURL({fileID:'cloud://invalid',ownerOpenid:'bob'}),null);

const storage=createStorageService({backend:{initialize(){},put(){},get(){},remove(){}},
  signingKey:'x'.repeat(32),publicBaseURL:'https://example.test'});
const key='a'.repeat(64);
const fileID='cloud://vhttpd/'+sha256Hex('prj_a\0env_a').slice(0,32)+'/'+key;
const row={owner_id:'bob',object_key:'v1',cloud_path:'avatars/bob_123.png'};
const reader={...scope,query:async(sql,params)=>{
  assert.deepEqual(params,['prj_a','env_a',key]);return {rows:[row]};
}};
const input={fileID,ownerOpenid:'bob'};
assert.match(await storage.getProfileAvatarURL(reader,input),/signature=/);
assert.equal((await storage.getTempFileURL(reader,{fileList:[fileID]})).fileList[0].status,1);
assert.equal(await storage.getProfileAvatarURL({...reader,env:'env_b'},input),null);
for (const path of ['private/bob_123.png','avatars/alice_123.png','avatars/bob_123.svg','avatars/bob_1.png/x']) {
  row.cloud_path=path;
  assert.equal(await storage.getProfileAvatarURL(reader,input),null);
}
console.log('PASS WeChat token partition, rotation, Relay identity, recipient and avatar scope');
