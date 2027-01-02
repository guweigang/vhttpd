import assert from 'node:assert/strict';
import http from 'node:http';
import {once} from 'node:events';
import {createRequire} from 'node:module';
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import {session,control} from '../cli/preview-session.mjs';
import {gateway} from '../cli/preview-gateway.mjs';
import {copyProject,generator} from '../cli/preview-build.mjs';

const host='127.0.0.1',env='env_test',origin='https://console.test';
let now=Date.now();
const s=session({now:()=>now});
const pin=i=>s.view(0).devices[i].code;
const old=pin(0);
now+=600000;
assert.equal(s.claim(old),undefined);
s.command('rotate','A');
assert(!s.claim(old));
const next=pin(0);
assert.equal(s.claim(next).slot,'A');
assert(!s.claim(next));
const end=s.view(0).end;
s.command('renew');
assert.equal(s.view(0).end,end+1800000);
now=end+1;
assert(s.alive());
for(let i=0;i<5;i++)s.command('renew');
assert.throws(()=>s.command('renew'),/LIMIT/);
now=s.limit;
assert(!s.alive());
assert.throws(()=>s.command('renew'),/EXPIRED/);

const mock=http.createServer(async(req,res)=>{
  if(req.url==='/v1/env_test/storage/file/id?signature=test')return res.end('test-bytes');
  const login=req.url==='/v1/env_test/auth/login';
  let raw='';
  for await(const b of req)raw+=b;
  assert(!req.headers['x-preview-code']);
  if(login)assert.equal(JSON.parse(raw).code,'wechat-code');
  else assert.equal(req.headers.authorization,'Bearer upstream-secret');
  if(req.url==='/v1/env_test/storage/temp-url')
    return res.end(JSON.stringify({url:target+'/storage/file/id?signature=test'}));
  res.end(JSON.stringify(login?{token:'upstream-secret',expiresAt:Date.now()+1e7}:
    {result:123,requestId:'req-test'}));
});
mock.listen(0,host);
await once(mock,'listening');
const target='http://'+host+':'+mock.address().port+'/v1/'+env;
const tmp=fs.mkdtempSync(path.join(os.tmpdir(),'vx-preview-test-'));
const live=session({});
const local=await control({env,origin,session:live,port:0,verify:async b=>b.proof==='yes'});
const lan=await gateway({host,port:0,target,session:live});
try{
  const base='http://'+host+':'+local.address().port;
  const call=(action,body={},source=origin)=>fetch(base+'/preview',{method:'POST',
    headers:{origin:source,'content-type':'application/json'},body:JSON.stringify({env_id:env,action,...body})});
  assert.equal((await call('challenge',{},'https://other.test')).status,403);
  const {challenge}=await (await call('challenge')).json();
  const grant={challenge,proof:'yes'};
  const {key}=await (await call('connect',grant)).json();
  assert(key);
  assert.equal((await call('connect',grant)).status,403);
  assert.equal((await call('status',{env_id:'env_other',key})).status,403);
  assert.equal((await call('renew',{key:'bad'})).status,401);
  const data=await (await call('status',{key})).json();
  const portal='http://'+host+':'+lan.port;
  const post=(route,body,headers)=>fetch(portal+route,{method:'POST',body:JSON.stringify(body),headers});
  const login=code=>post('/auth/login',{code:'wechat-code'},{'x-preview-code':code});
  const b=await (await login(data.devices[1].code)).json();
  assert(b.token&&b.token!=='upstream-secret');
  assert.equal((await login(data.devices[1].code)).status,401);
  assert.equal((await post('/preview',{key})).status,404);

  const app=path.join(tmp,'mini'),rel='miniprogram_npm/@vman/vxcloud';
  fs.mkdirSync(path.join(app,rel),{recursive:true});
  for(const f of ['client.js','index.js'])fs.copyFileSync(new URL('../sdk/'+f,import.meta.url),path.join(app,rel,f));
  fs.writeFileSync(path.join(app,'app.json'),'{}');
  fs.writeFileSync(path.join(app,'server.pem'),'secret');
  const appid='wx0123456789abcdef';
  fs.writeFileSync(path.join(tmp,'project.config.json'),JSON.stringify({appid,miniprogramRoot:'mini/'}));
  const dir=path.join(tmp,'copy');
  assert.throws(()=>copyProject(tmp,dir,{wx_app_id:'wrong'},portal,'run'),/AppID/);
  copyProject(tmp,dir,{wx_app_id:appid,env_id:env},portal,'run');
  assert(!fs.existsSync(path.join(dir,'miniprogram/server.pem')));
  const cache=new Map();
  globalThis.wx={getAccountInfoSync:()=>({miniProgram:{envVersion:'develop'}}),
    showModal:o=>o.success({confirm:true,content:data.devices[0].code}),login:o=>o.success({code:'wechat-code'}),
    getStorageSync:k=>cache.get(k),setStorageSync:(k,v)=>cache.set(k,v),removeStorageSync:k=>cache.delete(k),
    getSystemInfoSync:()=>({platform:'ios'}),request:async o=>{
      assert(o.url.startsWith(portal+'/'));
      const res=await post(o.url.slice(portal.length),o.data,o.header);
      o.success({statusCode:res.status,data:await res.json()});
    }};
  const sdk=createRequire(import.meta.url)(path.join(dir,'miniprogram',rel,'index.js'));
  sdk.init({env:'env_prod',endpoint:'https://other.test'});
  assert.equal((await sdk.callFunction({name:'hello'})).result,123);
  const deviceToken=[...cache.values()][0].token;
  const download=(await (await post('/storage/temp-url',{},{authorization:'Bearer '+deviceToken})).json()).url;
  assert(download.startsWith(portal+'/file/')&&!download.includes('signature'));
  assert.equal(await (await fetch(download)).text(),'test-bytes');
  const before=live.view(0).end;
  await call('renew',{key});
  assert(live.view(0).end>before);
  assert.equal((await sdk.callFunction({name:'hello'})).result,123);
  await call('rotate',{key,slot:'A'});
  assert.equal((await fetch(download)).status,403);
  await assert.rejects(sdk.callFunction({name:'hello'}),{status:401});
  assert.equal((await post('/functions/hello',{},{authorization:'Bearer '+b.token})).status,200);
  const trace=live.view(0).events;
  assert(trace.some(e=>e.slot==='B'&&e.requestId==='req-test'));
  assert(!JSON.stringify(trace).includes('secret'));
  let qr;
  const gen=generator(tmp,()=>dir,async(bin,args)=>{
    assert.equal(bin,'wechatide');
    if(args.includes('create_preview_qrcode')){
      qr=args.at(-1);return {stdout:'{"pending":true,"taskId":"test"}'};
    }
    assert.equal(args.at(-1),'test');
    fs.writeFileSync(qr,Buffer.from([255,216,255,217]));
    return {stdout:'{"ok":true,"result":{"files":['};
  });
  assert((await gen('generate')).pending);
  assert.match((await gen('confirm')).image,/^data:image\/jpeg/);
  live.stop();
  assert.equal((await post('/functions/hello',{},{authorization:'Bearer '+b.token})).status,403);
  console.log('PASS preview session, control, isolated SDK copy, device gateway, pending QR, expiry and revocation');
}finally{
  delete globalThis.wx;
  local.close();lan.close();mock.close();fs.rmSync(tmp,{recursive:true,force:true});
}
