import assert from 'node:assert/strict';
import {createRequire} from 'node:module';
import {generateKeyPairSync,randomBytes} from 'node:crypto';
import path from 'node:path';
import fs from 'node:fs';
import os from 'node:os';
import {compile} from '../preview-worker/build.mjs';
import {vault,partition} from '../preview-worker/vault.mjs';
import {validate} from '../preview-worker/source.mjs';
import {service} from '../preview-worker/service.mjs';
import {previewSource} from '../cli/preview-source.mjs';
const root=fs.mkdtempSync(path.join(os.tmpdir(),'vx-ci-test-'));
const scope={owner:'test',project:'project',env:'env_ci',appid:'wx1234567890abcdef'};
const other={...scope,owner:'other'};
const cwd=process.cwd();
process.chdir(root);
const app=path.join(root,'client');
const {privateKey:bytes}=generateKeyPairSync('rsa',{modulusLength:2048,privateKeyEncoding:{type:'pkcs8',format:'pem'}});
const image=Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=','base64');
try{
  fs.writeFileSync(root+'/master',randomBytes(32),{mode:0o600});
  const keys=vault(root,root+'/master');
  keys.put(scope,Buffer.from(bytes));
  assert.equal(keys.read(scope).toString(),bytes);
  const sealed=root+'/'+partition(scope)+'.sealed';
  assert(!fs.readFileSync(sealed).includes('PRIVATE KEY'));
  fs.copyFileSync(sealed,root+'/'+partition(other)+'.sealed');
  assert.throws(()=>keys.read(other));
  keys.remove(other);
  const sdk=app+'/miniprogram_npm/@vman/vxcloud';
  fs.mkdirSync(sdk,{recursive:true});
  fs.writeFileSync(root+'/project.config.json',JSON.stringify({appid:scope.appid,miniprogramRoot:'client/'}));
  fs.writeFileSync(app+'/app.json',JSON.stringify({pages:['home']}));
  fs.writeFileSync(app+'/app.js',"const cloud=require('@vman/vxcloud');App({onLaunch(){cloud.init({env:'env_old'})}})");
  fs.writeFileSync(app+'/home.js','Page({})');
  fs.writeFileSync(app+'/home.wxml','<view>cloud preview</view>');
  for(const f of ['index.js','client.js'])fs.copyFileSync(new URL('../sdk/'+f,import.meta.url),sdk+'/'+f);
  const env={wx_app_id:scope.appid,env_id:scope.env,env_name:'dev',status:'active',wx_secret_configured:true};
  let compiled=false;
  const build=async job=>{
    const dir=fs.mkdtempSync(root+'/build-');
    const ci=createRequire(new URL('../preview-worker/package.json',import.meta.url))('miniprogram-ci');
    // Offline compile must not ask WeChat for attributes of a synthetic AppID.
    const fake={Project:class extends ci.Project {
      async attr(){return ci.DefaultProjectAttr}
    },preview:async options=>{
      assert.equal(options.qrcodeFormat,'image');
      assert(fs.readFileSync(dir+'/upload.key').equals(Buffer.from(bytes)));
      assert.equal(fs.statSync(dir+'/upload.key').mode&0o777,0o600);
      const sdkFile=dir+'/project/miniprogram/miniprogram_npm/@vman/vxcloud/index.js';
      assert(fs.readFileSync(sdkFile,'utf8').includes(job.origin));
      if(process.argv.includes('--compile')){
        const result=await ci.getCompiledResult(options,dir+'/compiled.zip');
        const names=Object.keys(result);
        assert(names.length>1);
        assert(!names.some(x=>x.endsWith('.key')));
        assert(!Object.values(result).some(x=>Buffer.from(x).includes('PRIVATE KEY')));
        assert(Object.values(result).some(x=>Buffer.from(x).includes(job.origin)));
        console.log('PASS official miniprogram-ci compiled files',names.length);
      }
      fs.writeFileSync(options.qrcodeOutputDest,image);
    }};
    try{
      const result=await compile(fake,dir,{...job,key:job.key.toString('base64'),source:job.bytes.toString('base64')});
      assert(!fs.existsSync(dir+'/upload.key'));
      compiled=true;
      return result;
    }catch(e){console.error(e.message.slice(0,180));throw e}
  };
  const worker=service({keys,base:'https://preview.test',root:root+'/sources',build});
  const remote=(op,b)=>op==='envs.list'?{environments:[env]}:worker.control(scope,b);
  fs.writeFileSync(app+'/leak.js',bytes);
  await assert.rejects(previewSource(remote,scope.env,root,true));
  fs.unlinkSync(app+'/leak.js');
  for(const name of ['../x','/x','dir/../../x','x.key','cloudfunctions/hello.js','a\\b','secret.pem']){
    assert.throws(()=>validate(Buffer.from(JSON.stringify({appid:scope.appid,files:[{name,data:'YQ=='}]})),scope),/INVALID_PATH/);
  }
  const {revision}=await previewSource(remote,scope.env,root,true);
  assert(!worker.control(other,{action:'status'}).source);
  assert.throws(()=>worker.control(other,{action:'generate',revision}),/KEY_REQUIRED/);
  assert.throws(()=>worker.control(scope,{action:'generate',revision:'old'}),/SOURCE_CHANGED/);
  const {run}=worker.control(scope,{action:'generate',revision});
  let state;
  for(let i=0;i<600;i++){
    await new Promise(r=>setTimeout(r,100));
    state=worker.control(scope,{action:'status'});
    if(state.phase!=='building')break;
  }
  assert(compiled&&state.phase==='ready');
  assert(!JSON.stringify(state).includes('PRIVATE KEY'));
  assert.throws(()=>worker.control(other,{action:'stop',run}));
  fs.writeFileSync(app+'/home.wxml','<view>updated</view>');
  await previewSource(remote,scope.env,root,true);
  assert.throws(()=>worker.open({run,route:'/auth/login',code:state.devices[0].code}),/EXPIRED/);
  assert.equal(worker.control(scope,{action:'status'}).phase,'idle');
  worker.close();
  console.log('PASS key isolation, source validation, SDK injection, build cleanup, revocation');
}finally{process.chdir(cwd);fs.rmSync(root,{recursive:true,force:true})}
if(process.argv.includes('--compile'))process.exit(0);
