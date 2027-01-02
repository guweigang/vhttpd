import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import {invokeLocal} from '../cli/local.mjs';
import {proxyAdapters,resourceOperation,unpack,maxProxyFile} from '../lib/cloud/proxy.mjs';

const root = fs.mkdtempSync(path.join(os.tmpdir(),'vxcloud-hot-'));
const previous = process.env.VXCLOUD_TOKEN;
try {
  process.env.VXCLOUD_TOKEN='must-not-reach-worker';
  const save = (file,text)=>{
    const target = path.join(root,'cloudfunctions',file);
    fs.mkdirSync(path.dirname(target),{recursive:true});
    fs.writeFileSync(target,text);
  };
  save('hello/index.js',`
    const c=require('wx-server-sdk'); c.init();
    exports.main = async (event,ctx) => {
      if (ctx.isInternalCall !== false) throw Error('forged internal caller');
      if (event.read) await c.database().collection('todos').count();
      const child = await c.callFunction({name:'child',data:{OPENID:'spoof'}});
      return {child:child.result,secret:!!process.env.VXCLOUD_TOKEN,openid:ctx.OPENID};
    };`);
  save('child/index.js',`exports.main = (e,ctx) => [require('./version.json').value,e.OPENID,ctx.isInternalCall];`);
  save('child/version.json','{"value":1}');
  const options = {root,name:'hello',event:{read:true,isInternalCall:true},identity:{APPID:'app',OPENID:'test',UNIONID:''}};
  await assert.rejects(invokeLocal(options),/NOT_SUPPORTED/);
  const first = await invokeLocal({...options,proxy:async op=>{
    assert.deepEqual(op.steps,[['collection','todos'],['count']]);
    save('child/version.json','{"value":2}');
    return {result:{total:0}};
  }});
  assert.deepEqual(first.result,{child:[1,'test',true],secret:false,openid:'test'});
  const second = await invokeLocal({...options,event:{}});
  assert.deepEqual(second.result.child,[2,'test',true]);
  assert.notEqual(first.revision,second.revision);
} finally {
  if (previous===undefined) delete process.env.VXCLOUD_TOKEN;
  else process.env.VXCLOUD_TOKEN=previous;
  fs.rmSync(root,{recursive:true,force:true});
}

let sends=0;
const adapters=proxyAdapters(async ()=>{sends++;});
const db=adapters.database({check(){},track:fn=>Promise.resolve().then(fn)},{});
await assert.rejects(db.collection('todos').where({owner:undefined}).remove(),/JSON/);
assert.throws(()=>db.runTransaction(null),/callback/);
await assert.rejects(adapters.storage.uploadFile({}, {fileContent:Buffer.alloc(maxProxyFile+1)}),/FILE_TOO_LARGE/);
assert.equal(sends,0);
assert.throws(()=>unpack({$command:'constructor'}),/unknown command/);
await assert.rejects(resourceOperation({init(){},database:()=>({})},{type:'database',steps:[['query'],['get']]}),/invalid method/);
console.log('PASS local nested calls, invocation snapshot, hot update, secret isolation and proxy validation');

const {manifest,checkpoint,partBytes}=await import('../lib/cloud/transfer.mjs');
const cache=fs.mkdtempSync(path.join(os.tmpdir(),'vxcloud-parts-'));
try {
  const bytes=Buffer.alloc(partBytes+3,7),meta=manifest(bytes);
  const owner=['project','env','account','photo'];
  const store=checkpoint(cache,owner,meta);
  assert.throws(()=>store.save(0,Buffer.alloc(partBytes)),/PART_CORRUPTED/);
  store.save(0,bytes.subarray(0,partBytes));
  const [key]=fs.readdirSync(cache);
  assert.deepEqual(checkpoint(cache,owner,meta).missing(),[1]);
  for (let i=0;i<owner.length;i++) {
    const other=owner.slice();
    other[i]+='-other';
    assert.deepEqual(checkpoint(cache,other,meta).missing(),[0,1]);
  }
  fs.writeFileSync(path.join(cache,key,'0'),'damaged');
  assert.deepEqual(store.missing(),[0,1]);
  store.save(1,bytes.subarray(partBytes));
  store.save(0,bytes.subarray(0,partBytes));
  assert.deepEqual(store.assemble(),bytes);
  fs.utimesSync(path.join(cache,key),new Date(0),new Date(0));
  assert.deepEqual(checkpoint(cache,owner,meta).missing(),[0,1]);
} finally { fs.rmSync(cache,{recursive:true,force:true}); }
console.log('PASS per-owner checkpoints, damaged part replacement, expiry and checksum');

const {transfer}=await import('../lib/debug-transfer.mjs');
const {digest}=await import('../lib/cloud/transfer.mjs');
const claim={project:'p',env:'env_example',OPENID:'a',expires:Date.now()+5000};
let version=1;
const service={
  async owned(scope) {
    if (scope.identity.OPENID!=='a') throw Error('not owner');
    return {record:{size_bytes:partBytes+1,object_key:String(version),sha256:digest(Buffer.alloc(partBytes+1,version))}};
  },
  async readBlob(){return Buffer.alloc(partBytes+1,version);}
};
const download=(op,user=claim)=>transfer({runtime:{db:{}}},{},user,service,{fileID:'file',...op});
const old=await download({action:'download'});
const read={action:'read',index:0,sha:old.sha};
assert.equal(Buffer.from((await download(read)).data,'base64')[0],1);
await assert.rejects(download(read,{...claim,OPENID:'b'}),/not owner/);
version++;
await assert.rejects(download({...read,index:1}),/FILE_CHANGED/);
const fresh=await download({action:'download'});
assert.notEqual(fresh.sha,old.sha);
assert.equal(Buffer.from((await download({...read,index:1,sha:fresh.sha})).data,'base64')[0],2);
console.log('PASS cached download rechecks ownership and rejects mixed file versions');

const staging=fs.mkdtempSync(path.join(os.tmpdir(),'vxcloud-replace-'));
try {
  const bytes=Buffer.from('first'), meta=manifest(bytes);
  const owner=['p','env','alice','path'], other=['p','env','bob','path'];
  const start=(key,m)=>checkpoint(staging,key,m,{replaceStale:true});
  const old=start(owner,meta), foreign=start(other,meta);
  old.save(0,bytes);
  foreign.save(0,bytes);
  start(owner,manifest(Buffer.from('second')));
  assert.deepEqual(old.missing(),[]);
  const stale=new Date(Date.now()-180000);
  for(const entry of fs.readdirSync(staging))fs.utimesSync(path.join(staging,entry),stale,stale);
  start(owner,manifest(Buffer.from('third')));
  assert.deepEqual(old.missing(),[0]);
  assert.deepEqual(foreign.missing(),[]);
} finally { fs.rmSync(staging,{recursive:true,force:true}); }

const {resourceTransaction}=await import('../lib/cloud/storage.mjs');
for(const code of ['40001','COMMIT_RESPONSE_LOST']){
  let cleaned=false;
  const db={async transaction(fn){await fn({});throw Object.assign(Error(code),{code});}};
  await assert.rejects(resourceTransaction(db,{},async(tx,hooks)=>{
    hooks.onAbort.push(async()=>{cleaned=true;});
  }),{code});
  assert.equal(cleaned,code==='40001');
}

// Alternating 10 MiB downloads should not cause a full blob read per part.
// Force identical file IDs and versions to exercise the tenant component.
let reads=0, checks=0;
const cachedService={
  async owned(){checks++;return {record:{size_bytes:partBytes+1,object_key:'shared',sha256:old.sha}};},
  async readBlob(){reads++;return Buffer.alloc(partBytes+1,1);}
};
for(const env of ['left','right','left','right']){
  await transfer({runtime:{db:{}}},{},{...claim,env,expires:Date.now()+5000},cachedService,{...read,fileID:'file'});
}
assert.equal(reads,2);
assert.equal(checks,4);

const {createStorageService}=await import('../lib/cloud/storage.mjs');
const gcRoot=fs.mkdtempSync(path.join(os.tmpdir(),'vx-objects-'));
try{
  const disk=createStorageService({root:gcRoot,publicBaseURL:'https://example.invalid'});
  const input={cloudPath:'slot',fileContent:Buffer.from('content')};
  let closed=false;
  const scope={appId:'a',env:'e',identity:{OPENID:'u'},check(){if(closed)throw Error('expired');},
    query:async()=>({rows:[]}),transaction:async()=>{closed=true;throw Object.assign(Error(),{code:'40001'});}};
  await assert.rejects(disk.uploadFile(scope,input,{expectedSha:'0'.repeat(64)}),/FILE_CORRUPTED/);
  assert.deepEqual(fs.readdirSync(path.join(gcRoot,'objects')),[]);
  await assert.rejects(disk.uploadFile(scope,input));
  const objects=path.join(gcRoot,'objects');
  assert.deepEqual(fs.readdirSync(objects),[]);
  closed=false;
  scope.transaction=async()=>{throw Error('unknown');};
  await assert.rejects(disk.uploadFile(scope,input),/unknown/);
  const [blob]=fs.readdirSync(objects);
  const [owner]=fs.readdirSync(path.join(gcRoot,'pending'));
  const marker=path.join(gcRoot,'pending',owner,blob.slice(0,-5));
  fs.utimesSync(marker,0,0);
  await assert.rejects(disk.uploadFile({...scope,env:'other'},input));
  assert(fs.existsSync(marker));
  scope.query=async()=>({rows:[{owner_id:'u',object_key:blob.slice(0,-5)}]});
  await assert.rejects(disk.uploadFile(scope,input));
  assert(fs.existsSync(path.join(objects,blob)));
  assert(!fs.existsSync(marker));
}finally{fs.rmSync(gcRoot,{recursive:true,force:true});}
