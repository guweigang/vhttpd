// Private key arrives only over IPC and is never written into the project.
import fs from 'node:fs';
import {createRequire} from 'node:module';
const [compiler,projectPath,appid]=process.argv.slice(2);
process.umask(0o077);
process.once('message',async bytes=>{
  try{
    const ci=createRequire(import.meta.url)(compiler);
    const project=new ci.Project({appid,projectPath,type:'miniProgram',privateKey:bytes.toString('utf8'),ignores:['node_modules/**/*']});
    bytes.fill(0);
    const qr=process.cwd()+'/preview.jpg';
    await ci.preview({project,robot:1,desc:'VXCloud local dev',setting:{useProjectConfig:true},
      qrcodeFormat:'image',qrcodeOutputDest:qr,onProgressUpdate:()=>{}});
    process.send(fs.readFileSync(qr),()=>process.exit(0));
  }catch(e){
    bytes.fill(0);
    process.send(/白名单|invalid ip|ip whitelist|60020/i.test(String(e))?'IP':'FAILED',()=>process.exit(1));
  }
});
