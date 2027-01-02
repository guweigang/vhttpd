// Only the disposable, unprivileged build container runs this entrypoint.
// The protocol never returns compiler output, a stack trace, source, or key data.
import fs from 'node:fs';
import {createRequire} from 'node:module';
import {prepare} from './source.mjs';
import {pathToFileURL} from 'node:url';

export async function compile(ci,dir,job){
  const {scope,origin,run}=job;
  const projectPath=prepare(dir,scope,Buffer.from(job.source,'base64'),origin,run);
  const privateKeyPath=dir+'/upload.key',qr=dir+'/preview.jpg';
  fs.writeFileSync(privateKeyPath,Buffer.from(job.key,'base64'),{mode:0o600,flag:'wx'});
  try{
    const project=new ci.Project({appid:scope.appid,type:'miniProgram',projectPath,privateKeyPath,ignores:['node_modules/**/*']});
    await ci.preview({project,robot:1,desc:'VXCloud dev '+run.slice(0,10),setting:{useProjectConfig:true},
      qrcodeFormat:'image',qrcodeOutputDest:qr,onProgressUpdate:()=>{}});
    return fs.readFileSync(qr);
  }finally{fs.rmSync(privateKeyPath,{force:true})}
}

if(process.argv[1]&&pathToFileURL(process.argv[1]).href===import.meta.url){
  process.umask(0o077);
  try{
    const chunks=[];
    for await(const chunk of process.stdin)chunks.push(chunk);
    const ci=createRequire(import.meta.url)('miniprogram-ci');
    const qr=await compile(ci,fs.mkdtempSync('/tmp/job-'),JSON.parse(Buffer.concat(chunks)));
    process.stdout.write('\nVXQR '+qr.toString('base64')+'\n',()=>process.exit(0));
  }catch{process.exit(1)}
}
