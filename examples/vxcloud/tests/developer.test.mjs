import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import cloud from '../sdk/index.js';
import {inspect} from '../cli/project.mjs';

assert.throws(()=>cloud.login(),/INIT_REQUIRED/);
assert.throws(()=>cloud.init({env:'env_a',endpoint:'http://example.org'}),/INVALID_ENDPOINT/);
assert.throws(()=>cloud.init({env:'../env_a'}),/INVALID_ENV/);
const cache = new Map();
let logins=0, requests=0, completed=0;
const wxApi={
  getStorageSync:key=>cache.get(key),setStorageSync:(key,value)=>cache.set(key,value),
  removeStorageSync:key=>cache.delete(key),
  login:({success})=>success({code:String(++logins)}),
  request:({url,header,data,success})=>{
    const env = new URL(url).pathname.split('/')[2];
    if (url.endsWith('/auth/login')) return success({statusCode:200,data:{token:env,expiresAt:Date.now()+60000}});
    requests++;
    assert.equal(header.authorization,'Bearer '+env);
    success({statusCode:data.reject ? 401 : 200,data:{result:env}});
  }
};
const a = cloud.init({env:'env_a',wxApi});
const call = {name:'hello',complete:()=>completed++};
await Promise.all([a.callFunction(call),cloud.callFunction(call)]);
assert.equal(logins,1);
assert.equal(completed,2);
cloud.init({env:'env_b',wxApi});
assert.equal((await cloud.callFunction(call)).result,'env_b');
assert.equal((await a.callFunction(call)).result,'env_a');
await assert.rejects(a.callFunction({...call,data:{reject:true}}),{status:401});
assert.equal(requests,5);
await a.callFunction(call);
assert.equal(logins,3);
const root = fs.mkdtempSync(path.join(os.tmpdir(),'vxcloud-inspect-'));
try {
  const dir = path.join(root,'cloudfunctions','hello');
  fs.mkdirSync(dir,{recursive:true});
  fs.writeFileSync(path.join(dir,'index.js'),"require('wx-server-sdk')\ndb.collection('x').watch({})");
  fs.writeFileSync(path.join(dir,'.env'),'private');
  const {report,files} = inspect(root);
  assert.equal(files.length,1);
  assert.deepEqual(report.functions,['hello']);
  assert.equal(report.issues[0].line,2);
  fs.symlinkSync(path.join(dir,'.env'),path.join(dir,'secret.js'));
  assert.throws(()=>inspect(root),/符号链接/);
} finally { fs.rmSync(root,{recursive:true,force:true}); }
console.log('PASS SDK sessions, callbacks, no replay and CLI inspection');
