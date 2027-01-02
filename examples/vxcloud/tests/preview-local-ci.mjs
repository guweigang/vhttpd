// Compile actual gray copies with synthetic signing material. Never call preview/upload.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import assert from 'node:assert/strict';
import {generateKeyPairSync,randomBytes} from 'node:crypto';
import {createRequire} from 'node:module';
import {build} from './gray-build.mjs';
const ci=createRequire(new URL('../preview-worker/package.json',import.meta.url))('miniprogram-ci');
class Offline extends ci.Project {
  async attr(){return ci.DefaultProjectAttr}
}
const privateKey=generateKeyPairSync('rsa',{modulusLength:2048}).privateKey.export({type:'pkcs1',format:'pem'});
const root=fs.mkdtempSync(path.join(os.tmpdir(),'vx-local-ci-'));
try{
  for(const name of ['bodytest','meetup']){
    const origin='http://192.168.1.7:'+(name==='bodytest'?21461:21463);
    build(root,{name,env:'env_offline',run:randomBytes(32).toString('hex'),origin,dual:true});
    const projectPath=path.join(root,name);
    const {appid}=JSON.parse(fs.readFileSync(projectPath+'/project.config.json'));
    const project=new Offline({appid,type:'miniProgram',privateKey,projectPath,ignores:['node_modules/**/*']});
    const files=await ci.getCompiledResult({project,setting:{useProjectConfig:true},onProgressUpdate:()=>{}},root+'/'+name+'.zip');
    assert(!Object.keys(files).some(f=>/\.(key|pem|p12)$/.test(f)));
    const output=Object.values(files).map(x=>Buffer.from(x));
    assert(output.some(x=>x.includes(origin)));
    assert(!output.some(x=>x.includes('PRIVATE KEY')||x.includes('bullsoft.org')));
    console.log('PASS offline',name,Object.keys(files).length);
  }
}finally{fs.rmSync(root,{recursive:true,force:true})}
process.exit(0);
