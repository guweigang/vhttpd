// Exercise the CLI as packed, including the IPC boundary, without a WeChat account.
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import assert from 'node:assert/strict';
import {generateKeyPairSync} from 'node:crypto';
import vm from 'node:vm';
import {File} from 'node:buffer';
const home=fs.mkdtempSync(path.join(os.tmpdir(),'vx-preview-test-'));
try{
  const folder=path.join(home,'build');
  fs.mkdirSync(folder);
  for(const f of ['preview-build','preview-session','preview-ci','preview-compile','vault','enrollment']){
    fs.copyFileSync(new URL('../cli/'+f+'.mjs',import.meta.url),path.join(home,f+'.mjs'));
  }
  const module=path.join(home,'node_modules/miniprogram-ci');
  fs.mkdirSync(module,{recursive:true});
  fs.writeFileSync(module+'/index.js',`
    const fs=require('node:fs'),assert=require('node:assert/strict');
    exports.Project=class {
      constructor(opts){
        assert.equal(opts.appid,'wx1234567890abcdef');
        assert(!process.env.VXCLOUD_TOKEN);
        assert(!opts.privateKeyPath);
        assert.equal(require('node:crypto').createPrivateKey(opts.privateKey).asymmetricKeyType,'rsa');
        assert.deepEqual(fs.readdirSync(opts.projectPath),['project.config.json']);
      }
    };
    exports.preview=async opts=>{
      assert.equal(opts.qrcodeFormat,'image');
      fs.writeFileSync(opts.qrcodeOutputDest,Buffer.from('ffd80000ffd9','hex'));
    };
  `);
  const {localCI}=await import(path.join(home,'preview-ci.mjs'));
  const appid='wx1234567890abcdef';
  const opts={home,folder,appid,authority:'http://127.0.0.1',user:'alice',project:'shop',env:'dev',
    prepare(work){
      const project=path.join(work,'copy');
      fs.mkdirSync(project);
      fs.writeFileSync(project+'/project.config.json',JSON.stringify({appid}));
      return project;
    }};
  const ci=localCI(opts);
  const {scope}=ci.status();
  const ctx={window:{isSecureContext:true},crypto,TextEncoder,atob,btoa};
  vm.runInNewContext(fs.readFileSync(new URL('../console/preview.js',import.meta.url),'utf8'),ctx);
  const key=generateKeyPairSync('rsa',{modulusLength:2048}).privateKey.export({type:'pkcs1',format:'pem'});
  const file=new File([key],'private.'+appid+'.key');
  const seal=async()=>({action:'keyImport',...await ctx.sealPreviewKey(file,scope,ci.challenge())});
  const first=await seal();
  assert.throws(()=>ci.update({...first,box:'AAAA'+first.box.slice(4)}),/KEY_IMPORT_FAILED/);
  assert.throws(()=>ci.update(first),/KEY_CHALLENGE_EXPIRED/);
  assert(!ci.status().configured);
  ci.update(await seal());
  const stale=await seal();
  const concurrent=localCI(opts);
  concurrent.update({action:'keyRemove',stamp:concurrent.challenge().stamp});
  assert.throws(()=>ci.update(stale),/KEY_CHALLENGE_EXPIRED/);
  ci.update(await seal());
  process.env.VXCLOUD_TOKEN='synthetic';
  assert.match((await ci.generate()).image,/^data:image\/jpeg;base64,/);
  assert.deepEqual(fs.readdirSync(folder),[]);
  console.log('PASS encrypted enrollment, tamper, replay, concurrent deletion and local preview subprocess');
}finally{fs.rmSync(home,{recursive:true,force:true})}
