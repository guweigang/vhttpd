// Local only. Recreate the last-part/finish boundary under repeatable latency
// without uploading anything. Keep the worker's actual 25 s deadline.
import {invokeLocal} from '../cli/local.mjs';
import {setTimeout as delay} from 'node:timers/promises';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import assert from 'node:assert/strict';
const root=fs.mkdtempSync(path.join(os.tmpdir(),'vxcloud-deadline-'));
try {
  const dir=path.join(root,'cloudfunctions','large');
  fs.mkdirSync(dir,{recursive:true});
  fs.writeFileSync(path.join(dir,'index.js'),`
    const c=require('wx-server-sdk');c.init();
    exports.main=async()=> (await c.uploadFile({cloudPath:'test.bin',fileContent:Buffer.alloc(10485760,1)})).fileID;`);
  for(const serial of [true,false]){
    const start=Date.now();
    let tail=Promise.resolve(),parts=0,finish=0;
    const proxy=async op=>{
      if(op.action==='status')return {result:{missing:op.meta.parts.map((_,i)=>i)}};
      if(op.action==='part'){
        const work=()=>delay(880);
        if(serial)await (tail=tail.then(work));else await work();
        parts++;
        return {result:{}};
      }
      assert.equal(op.action,'finish');
      assert.equal(parts,27);
      finish++;
      await delay(1750);
      return {result:{fileID:'ok'}};
    };
    const call=invokeLocal({root,name:'large',event:{},identity:{APPID:'a',OPENID:'u'},proxy});
    if(serial)await assert.rejects(call,/FUNCTION_TIMEOUT/);
    else assert.equal((await call).result,'ok');
    assert.equal(parts,27);
    assert.equal(finish,1);
    console.log('PASS',serial?'serial timeout':'overlapped success',Date.now()-start,'ms');
  }
} finally {fs.rmSync(root,{recursive:true,force:true})}
