import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import {fork} from 'node:child_process';
import {createRequire} from 'node:module';
import {createHash,randomBytes} from 'node:crypto';
import {vault,partition} from './vault.mjs';
import {enrollment} from './enrollment.mjs';
import {previewImage} from './preview-build.mjs';

function privateDir(dir){
  fs.mkdirSync(dir,{recursive:true,mode:0o700});
  const st=fs.lstatSync(dir);
  if(!st.isDirectory()||(st.mode&0o077))throw Error('预览密钥目录必须仅当前用户可读写');
  return dir;
}

// Separate namespace per Relay authority and authenticated principal.
export function localCI({authority,user,project,env,appid,folder,prepare,home=os.homedir()}){
  const owner=createHash('sha256').update(JSON.stringify([authority,user])).digest('hex');
  const scope={owner,project,env,appid};
  partition(scope);
  const dir=privateDir(path.join(home,'.vxcloud-preview'));
  const master=path.join(dir,'master');
  try{fs.writeFileSync(master,randomBytes(32),{flag:'wx',mode:0o600})}
  catch(e){if(e.code!=='EEXIST')throw e}
  const keys=vault(privateDir(path.join(dir,'keys')),master);
  let importer,child,compiler;
  const require=createRequire(import.meta.url);
  for(const name of ['miniprogram-ci','../preview-worker/node_modules/miniprogram-ci']){
    try{compiler=require.resolve(name);break}catch{}
  }
  return {
    status:()=>({scope,configured:keys.has(scope),installed:!!compiler}),
    challenge:()=> (importer??=enrollment(keys)).challenge(scope),
    update(body){
      if(!importer)throw Error('KEY_CHALLENGE_EXPIRED');
      importer.update(scope,body);
    },
    stop(){child?.kill('SIGKILL')},
    async generate(){
      if(!compiler||!keys.has(scope))throw Error('CI_UNAVAILABLE');
      const work=fs.mkdtempSync(path.join(folder,'ci-'));
      let secret;
      try{
        const projectPath=await prepare(work);
        if(JSON.parse(fs.readFileSync(path.join(projectPath,'project.config.json'))).appid!==appid)throw Error('APPID');
        secret=keys.read(scope);
        // Compiler gets no Relay token, master key, user HOME or inherited CLI arguments.
        const result=await new Promise((resolve,reject)=>{
          child=fork(new URL('preview-compile.mjs',import.meta.url),[compiler,projectPath,appid],{
            cwd:work,env:{HOME:work,TMPDIR:work,PATH:process.env.PATH},execArgv:[],
            stdio:['ignore','ignore','ignore','ipc'],serialization:'advanced',timeout:180000,killSignal:'SIGKILL'
          });
          let result;
          child.once('message',msg=>{result=msg});
          child.on('error',reject);
          child.once('exit',code=>code===0&&Buffer.isBuffer(result)?resolve(result):reject(Error(result==='IP'?'CI_IP':'CI_FAILED')));
          child.send(secret,err=>{if(err)reject(err)});
        });
        return {image:previewImage(result)};
      }finally{
        secret?.fill(0);child?.kill();child=null;
        fs.rmSync(work,{force:true,recursive:true});
      }
    }
  };
}
