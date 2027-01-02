import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {once} from 'node:events';
import {service} from '../preview-worker/service.mjs';
import {listener} from '../preview-worker/server.mjs';
import {previewSource} from '../cli/preview-source.mjs';

export async function previewE2E({httpJson,alice,bob,aliceConn,bobConn,devId,aliceEnvId}){
  const root=fs.mkdtempSync(path.join(os.tmpdir(),'vx-probe-'));
  const keys={has:()=>true,read:()=>Buffer.from('fixture-key')};
  const worker=service({keys,root:path.join(root,'store'),base:'https://fixture.invalid',
    build:async ({origin,scope})=>{
      assert.match(origin,/^https:\/\/fixture\.invalid\/preview\/[a-f0-9]{64}$/);
      assert.equal(scope.env,devId);
      return Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=','base64');
    }});
  const server=listener(worker,process.env.VXCLOUD_PREVIEW_TOKEN);
  server.listen(Number(process.env.VXCLOUD_PREVIEW_PORT),'127.0.0.1');
  await once(server,'listening');
  try{
    const control=async(action,extra={},user=alice,status=200)=>{
      const res=await httpJson('/api/console/preview/cloud',{method:'POST',token:user.body.token,step:'a',body:{env_id:devId,action,...extra}});
      assert.equal(res.status,status,action+' '+res.status+' '+res.body?.error?.code);
      return res.body;
    };
    await control('status',{},bob,404);
    await control('status',{env_id:aliceEnvId},alice,403);
    const init=await control('status');
    assert.equal(init.phase,'idle');
    assert.equal((await bobConn.ws.rpc('workbench/remote/preview.source',{env_id:devId,action:'begin'})).status,404);
    const sdk=path.join(root,'mini/miniprogram_npm/@vman/vxcloud');
    fs.mkdirSync(sdk,{recursive:true});
    fs.writeFileSync(path.join(root,'project.config.json'),JSON.stringify({appid:init.scope.appid,miniprogramRoot:'mini/'}));
    fs.writeFileSync(path.join(root,'mini/app.json'),'{}');
    fs.writeFileSync(path.join(root,'mini/asset.bin'),Buffer.alloc(260000,7));
    fs.copyFileSync(new URL('../sdk/index.js',import.meta.url),path.join(sdk,'index.js'));
    const remote=async(op,b)=>{
      const res=await aliceConn.ws.rpc('workbench/remote/'+op,{env_id:devId,...b});
      assert.equal(res.status,200,op+' '+res.status+' '+res.body?.error?.code);
      return res.body;
    };
    const {revision}=await previewSource(remote,devId,root,true);
    const start=await control('generate',{revision});
    const state=await control('status');
    assert.equal(state.phase,'ready');
    const run=state.run;
    const post=(route,token,body={fileList:[]})=>httpJson('/preview/'+run+route,{method:'POST',token,body});
    const login=async pin=>{
      const res=await fetch(process.env.VXCLOUD_BASE_URL+'/preview/'+run+'/auth/login',{method:'POST',
        headers:{'x-preview-code':pin,'content-type':'application/json'},body:JSON.stringify({code:'mp_code_1'})});
      const value=await res.json();
      return {status:res.status,...value};
    };
    const [a,b]=state.devices;
    const first=await login(a.code);
    assert.equal(first.status,200,first.error?.code);
    assert.equal((await login(a.code)).status,401);
    const second=await login(b.code);
    assert.equal(second.slot,'B');
    assert.equal((await httpJson('/v1/'+devId+'/storage/temp-url',{method:'POST',token:first.token,body:{fileList:[]}})).status,401);
    const upload=await post('/storage/upload',first.token,{cloudPath:'preview/check.txt',base64:'YWJj'});
    assert.equal(upload.status,200,upload.body?.error?.code);
    const files={fileList:[upload.body.fileID]};
    const request=await post('/storage/temp-url',first.token,files);
    assert.equal((await post('/storage/delete',first.token,files)).status,200);
    assert.equal(request.status,200,request.body?.error?.code);
    assert((await control('renew',{run})).end>start.end);
    await control('rotate',{slot:'A',run});
    assert.equal((await post('/storage/temp-url',first.token)).status,401);
    assert.equal((await post('/storage/temp-url',second.token,files)).status,200);
    assert((await control('status')).events.some(e=>e.slot==='B'&&e.status===200));
    await control('stop',{run});
    assert.equal((await post('/storage/temp-url',second.token,files)).status,401);
    await control('discard');
    console.log('PASS cloud preview Workbench chunks, vhttpd auth, dual devices, rotation, renew and stop');
  }finally{
    server.close();server.closeAllConnections();worker.close();fs.rmSync(root,{recursive:true,force:true});
  }
}
