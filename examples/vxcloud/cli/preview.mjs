import {localCI} from './preview-ci.mjs';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {control,session,nonce} from './preview-session.mjs';
import {copyProject,generator} from './preview-build.mjs';
import {gateway} from './preview-gateway.mjs';

export async function preview(remote,closed,{env,host,root='.',port=21460,console:consoleOrigin},fixture){
  port=Number(port);
  if(!Number.isInteger(port)||port<1024||port>65534)throw Error('请输入有效的本地控制端口');
  const addresses=Object.values(os.networkInterfaces()).flat().filter(a=>
    a.family==='IPv4'&&/^(192\.168\.|10\.|172\.(1[6-9]|2\d|3[01])\.)/.test(a.address)).map(a=>a.address);
  if(!host&&addresses.length===1)host=addresses[0];
  if(!addresses.includes(host))throw Error('请用 --host 指定本机局域网地址 '+addresses.join(' / '));
  const info=await remote('capabilities');
  if(!info.capabilities.includes('preview.verify'))throw Error('请先更新微信云服务端及 Workbench Relay 路由');
  const e=(await remote('envs.list')).environments.find(x=>x.env_id===env);
  if(!e||e.env_name!=='dev'||e.status!=='active'||!e.wx_app_id)throw Error('请选择已配置 AppID 的 dev 环境');
  const base=new URL(e.public_base_url);
  if(base.pathname!=='/v1/'+env||base.search||base.hash||base.username||base.password||
    !(base.protocol==='https:'||base.protocol==='http:'&&base.hostname==='127.0.0.1'))throw Error('无效开发环境地址');
  const origin='http://'+host+':'+(port+1),run=nonce();
  root=fs.realpathSync(root);
  const folder=fs.mkdtempSync(path.join(os.tmpdir(),'vx-preview-'));
  const prepare=work=>{
    if(fixture)return fixture.prepare(work,{origin,run,env});
    const dir=path.join(work,'app');
    copyProject(root,dir,e,origin,run);
    return dir;
  };
  const generate=generator(folder,prepare);
  const ci=localCI({authority:base.origin,user:info.principal.id,project:e.project_id,env,
    appid:fixture?.appid||e.wx_app_id,folder,prepare});
  let finish,lan,local,timer;
  const done=new Promise(resolve=>{finish=resolve});
  const s=session({generate,ci,onDrop:d=>lan?.drop(d),onStop:finish});
  const stop=()=>s.stop();
  try{
    lan=await gateway({host,port:port+1,target:e.public_base_url,session:s,fixture});
    local=await control({env,origin:consoleOrigin||base.origin,port,session:s,verify:async body=>{
      const result=await remote('preview.verify',body);
      return result.verified===true&&result.project_id===e.project_id&&result.wx_app_id===e.wx_app_id;
    }});
    timer=setInterval(()=>{if(!s.alive())stop()},1000);
    process.once('SIGINT',stop);
    process.once('SIGTERM',stop);
    console.log('微信云真机预览',env,'本地控制端口',port,'手机网关',origin,'请在控制台打开真机预览。Ctrl+C 停止');
    await Promise.race([closed,done]);
  }finally{
    ci.stop();stop();clearInterval(timer);
    process.off('SIGINT',stop);process.off('SIGTERM',stop);
    local?.close();lan?.close();
    fs.rmSync(folder,{recursive:true,force:true});
  }
}
