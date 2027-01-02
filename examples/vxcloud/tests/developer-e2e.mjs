import {connect} from '../cli/relay.mjs';
import {directHandler} from '../cli/local.mjs';
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import assert from 'node:assert/strict';
import {execFile,spawn} from 'node:child_process';
import {promisify} from 'node:util';
import {fileURLToPath} from 'node:url';
import {once} from 'node:events';
import http from 'node:http';
import cloud from '../sdk/index.js';

export async function developerTest(envId,pat,openid) {
  const bin = fileURLToPath(new URL('../cli/vxcloud.mjs',import.meta.url));
  const env = {VXCLOUD_TRANSFER_TIMING:"1",VXCLOUD_TOKEN:pat,VXCLOUD_RELAY_URL:process.env.VXCLOUD_RELAY_URL,VXCLOUD_ENV:envId};
  const run = async (...args)=>JSON.parse((await promisify(execFile)(process.execPath,[bin,...args],{env,timeout:25000})).stdout);
  assert.ok((await run('envs')).environments.some(e=>e.env_id===envId));
  assert.ok((await run('logs')).logs.some(l=>l.open_id===openid));
  const status=await run('logs','--health');
  assert.equal(status.health.budget.database_bytes_limit,65536);
  assert.equal(status.health.budget.storage_bytes_limit,10485760);
  function phone(code) {
    const cache = new Map();
    return cloud.init({env:envId,endpoint:process.env.VXCLOUD_BASE_URL,wxApi:{
      login:({success})=>success({code}),
      setStorageSync:(k,v)=>cache.set(k,v),getStorageSync:k=>cache.get(k),removeStorageSync:k=>cache.delete(k),
      request:({url,header,data,success,fail})=>fetch(url,{method:'POST',headers:header,body:JSON.stringify(data),
        signal:AbortSignal.timeout(30000)}).then(async r=>success({statusCode:r.status,data:await r.json()})).catch(fail)
    }});
  }
  const a = phone('mp_code_1'), b = phone('other');
  await directTest(bin,env,openid,a,b);
  await resumeTest(env,openid,a);
  const local = http.createServer((req,res)=>{
    assert.equal(req.url,'/functions/todo');
    assert.equal(req.headers.authorization,undefined);
    res.end('{"result":{"ver":"local"}}');
  });
  local.listen(0,'127.0.0.1');
  await once(local,'listening');
  const start = ttl => spawn(process.execPath,[bin,'debug','--openid',openid,'--port',String(local.address().port),'--ttl',ttl],{env,stdio:['ignore','pipe','inherit']});
  try {
    for (const signal of ['SIGKILL','SIGINT',null]) {
      const child = start(signal ? '30' : '2');
      const exit = once(child,'exit');
      try {
        const ready = await Promise.race([once(child.stdout,'data'),exit]);
        assert.ok(JSON.parse(String(ready[0])).active);
        assert.equal((await a.callFunction({name:'todo'})).result.ver,'local');
        assert.equal((await b.callFunction({name:'todo'})).result.ver,'v1');
        if (signal) child.kill(signal);
        const [code] = await exit;
        if (signal !== 'SIGKILL') assert.equal(code,0);
        assert.equal((await a.callFunction({name:'todo'})).result.ver,'v1');
      } finally {
        if (child.exitCode===null && !child.signalCode) child.kill();
      }
    }
  } finally {
    local.close();
  }
}

export async function deployTest(envId,pat,source) {
  const bin = fileURLToPath(new URL('../cli/vxcloud.mjs',import.meta.url));
  const env = {VXCLOUD_TOKEN:pat,VXCLOUD_RELAY_URL:process.env.VXCLOUD_RELAY_URL,VXCLOUD_ENV:envId};
  const root = fs.mkdtempSync(path.join(os.tmpdir(),'vxcloud-release-'));
  try {
    const dir = path.join(root,'cloudfunctions','todo');
    fs.mkdirSync(dir,{recursive:true});
    fs.writeFileSync(path.join(dir,'index.js'),source);
    const {stdout} = await promisify(execFile)(process.execPath,[bin,'deploy','--root',root,'--apply'],{env,timeout:30000});
    const [preview,commit] = stdout.trim().split('\n').map(line=>JSON.parse(line));
    assert.equal(preview.files[0].action,'replace');
    assert.equal(commit.status,'completed');
    assert.equal(preview.artifact_sha256,commit.artifact_sha256);
    console.log('PASS SDK, CLI release, account takeover and disconnect recovery');
  } finally { fs.rmSync(root,{recursive:true,force:true}); }
}

async function directTest(bin,env,openid,a,b) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(),'vxcloud-direct-'));
  const dir = path.join(root,'cloudfunctions','todo');
  fs.mkdirSync(dir,{recursive:true});
  fs.writeFileSync(path.join(dir,'part.js'),"module.exports = 'first'");
  fs.writeFileSync(path.join(dir,'index.js'),`
    const cloud = require('wx-server-sdk');
    cloud.init();
    const db = cloud.database();
    exports.main = async event => {
      const {OPENID,ENV} = cloud.getWXContext();
      const ver = require('./part');
      if (event.large) {
        const bytes=Buffer.alloc(10485760,157);
        bytes[999999]=71;
        const {fileID}=await cloud.uploadFile({cloudPath:'debug/large.bin',fileContent:bytes});
        const {fileContent}=await cloud.downloadFile({fileID});
        await cloud.deleteFile({fileList:[fileID]});
        return [fileContent.length,fileContent[999999],fileContent[10485759]];
      }
      if (event.quick) return {ver,count:(await db.collection('debug_docs').count()).total};
      const docs = db.collection('debug_docs');
      const {_id} = await docs.add({data:{owner:OPENID,n:1}});
      try {
        await db.runTransaction(async tx=>{
          await tx.collection('debug_docs').doc(_id).update({data:{n:99}});
          throw Error('cancel');
        });
      } catch (e) { if (e.message!=='cancel') throw e; }
      const observed = await db.runTransaction(async tx=>{
        const doc = tx.collection('debug_docs').doc(_id);
        if ((await doc.get()).data.n!==1) throw Error('rollback failed');
        await doc.update({data:{n:db.command.inc(2)}});
        const matches = await tx.collection('debug_docs').where({owner:OPENID,n:3}).limit(1).get();
        if (matches.data[0]?._id!==_id) throw Error('transaction query failed');
        return (await doc.get()).data.n;
      });
      if (observed!==3) throw Error('transaction read failed');
      const {data} = await docs.where({owner:OPENID,n:db.command.gte(3)}).get();
      await docs.doc(_id).remove();
      const {fileID} = await cloud.uploadFile({cloudPath:'debug/file.bin',fileContent:Buffer.from([0,255,3])});
      const {fileContent} = await cloud.downloadFile({fileID});
      const urls = await cloud.getTempFileURL({fileList:[fileID]});
      await cloud.deleteFile({fileList:[fileID]});
      return {ver,OPENID,ENV,n:data[0].n,bytes:[...fileContent],status:urls.fileList[0].status};
    };`);
  const child = spawn(process.execPath,[bin,'debug','--openid',openid,'--root',root,'--resources','--ttl','30'],{env,stdio:['ignore','pipe','inherit']});
  const exit = once(child,'exit');
  try {
    const ready = await Promise.race([once(child.stdout,'data'),exit]);
    assert.ok(JSON.parse(String(ready[0])).active);
    const result = (await a.callFunction({name:'todo',data:{OPENID:'spoofed'}})).result;
    assert.deepEqual(result,{ver:'first',OPENID:openid,ENV:env.VXCLOUD_ENV,n:3,bytes:[0,255,3],status:0});
    assert.deepEqual((await a.callFunction({name:'todo',data:{large:true}})).result,[10485760,71,157]);
    fs.writeFileSync(path.join(dir,'part.js'),"module.exports = ");
    await assert.rejects(a.callFunction({name:'todo',data:{quick:true}}),{status:500});
    fs.writeFileSync(path.join(dir,'part.js'),"module.exports = 'second'");
    const parallel = await Promise.all([1,2].map(()=>a.callFunction({name:'todo',data:{quick:true}})));
    for (const call of parallel) assert.deepEqual(call.result,{ver:'second',count:0});
    assert.equal((await b.callFunction({name:'todo'})).result.ver,'v1');
    console.log('PASS direct invocation, database, binary storage and hot reload');
  } finally {
    if (child.exitCode===null && !child.signalCode) child.kill();
    await exit;
    fs.rmSync(root,{recursive:true,force:true});
  }
}

async function resumeTest(env,openid,phone) {
  const root=fs.mkdtempSync(path.join(os.tmpdir(),'vxcloud-resume-'));
  const dir=path.join(root,'cloudfunctions','todo');
  fs.mkdirSync(dir,{recursive:true});
  fs.writeFileSync(path.join(dir,'index.js'),`
    const cloud=require('wx-server-sdk');
    cloud.init();
    exports.main=async e=>{
      if (e.tx) {
        const db=cloud.database();
        if (e.tx==='check') return db.collection('abandoned').count();
        return db.runTransaction(tx=>tx.collection('abandoned').add({data:{n:1}}));
      }
      if (!e.fileID) return cloud.uploadFile({cloudPath:'resume.bin',fileContent:Buffer.alloc(1050000,77)});
      const {fileContent}=await cloud.downloadFile({fileID:e.fileID});
      await cloud.deleteFile({fileList:[e.fileID]});
      return [fileContent.length,fileContent[1000000]];
    };`);
  async function session(data,drop) {
    const indices=[];
    const handle=directHandler(env.VXCLOUD_ENV,openid,root,async body=>{
      const {action,index}=body.operation;
      if (data.tx && action==='commit') {
        indices.push('commit');
        conn.close();
        throw Error('disconnect before commit');
      }
      if (['part','read'].includes(action)) {
        if (drop && index===1) {
          conn.close();
          throw Error('simulated disconnect');
        }
        indices.push(index);
      }
      return conn.rpc('workbench/remote/debug.resource',body);
    });
    const conn=await connect(env.VXCLOUD_RELAY_URL,env.VXCLOUD_TOKEN,handle);
    try {
      await conn.rpc('debug/control',{action:'start',app_id:env.VXCLOUD_ENV,accounts:[openid],ttl_ms:15000});
      const promise=phone.callFunction({name:'todo',data});
      if (drop) {
        await assert.rejects(promise);
        assert.deepEqual(indices,data.tx ? ['commit'] : [0]);
      } else {
        const {result}=await promise;
        if (!data.tx) assert.deepEqual(indices,[1,2]);
        return result;
      }
    } finally { conn.close(); await conn.closed; }
  }
  try {
    await session({tx:'drop'},true);
    await session({},true);
    const {fileID}=await session({},false);
    await session({fileID},true);
    assert.deepEqual(await session({fileID},false),[1050000,77]);
    await new Promise(resolve=>setTimeout(resolve,5200));
    assert.equal((await session({tx:'check'},false)).total,0);
    console.log('PASS fresh Relay sessions resume upload and download without retransmitting part zero');
  } finally { fs.rmSync(root,{recursive:true,force:true}); }
}
