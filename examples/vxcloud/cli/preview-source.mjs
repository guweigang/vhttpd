import fs from 'node:fs';
import path from 'node:path';
import {createHash} from 'node:crypto';

export function packClient(root,env){
  root=fs.realpathSync(root);
  const cfg=JSON.parse(fs.readFileSync(path.join(root,'project.config.json'),'utf8'));
  if(env.env_name!=='dev'||env.status!=='active'||cfg.appid!==env.wx_app_id||
    !/^wx[a-f0-9]{16}$/i.test(cfg.appid)||!env.wx_secret_configured)throw Error('请选择同 AppID 且已配置微信登录的 dev 环境');
  const dir=path.resolve(root,cfg.miniprogramRoot||'.');
  if(!dir.startsWith(root+path.sep)||fs.realpathSync(dir)!==dir)throw Error('需要独立的 miniprogramRoot 子目录');
  let total=0;
  const files=[];
  function visit(folder){
    for(const item of fs.readdirSync(folder,{withFileTypes:true}).sort((a,b)=>a.name.localeCompare(b.name,'en'))){
      if(/^(\.|node_modules$|cloudfunctions$|server$|project\..*config\.json$)|\.(map|sql)$/i.test(item.name))continue;
      const file=path.join(folder,item.name),name=path.relative(dir,file).split(path.sep).join('/');
      if(item.isDirectory()){visit(file);continue}
      if(!item.isFile()||/^(private\.)|\.(pem|key|crt|pfx|p12|env)$/i.test(item.name))throw Error('拒绝密钥或特殊文件 '+name);
      if(files.length>=4096||(total+=fs.statSync(file).size)>16777216)throw Error('客户端超出 16 MiB / 4096 文件限制');
      const data=fs.readFileSync(file);
      if(/-----BEGIN [^\n-]*PRIVATE KEY-----|\b(?:wxAppSecret|appSecret|VXCLOUD_TOKEN)["']?\s*[:=]\s*["'][^"']+/i.test(data.toString('latin1')))
        throw Error('发现疑似凭据 '+name);
      files.push({name,data:data.toString('base64')});
    }
  }
  visit(dir);
  for(const required of ['app.json','miniprogram_npm/@vman/vxcloud/index.js'])
    if(!files.some(f=>f.name===required))throw Error('缺少 '+required+'，请先构建 npm');
  const bytes=Buffer.from(JSON.stringify({appid:cfg.appid,typescript:cfg.setting?.useCompilerPlugins?.includes('typescript')===true,files}));
  if(bytes.length>24*1024*1024)throw Error('客户端超出编码限制');
  const revision=createHash('sha256').update(bytes).digest('hex');
  return {bytes,revision,total,files:files.map(f=>f.name)};
}

export async function previewSource(remote,env,root,apply){
  const e=(await remote('envs.list')).environments.find(x=>x.env_id===env);
  if(!e)throw Error('找不到当前租户的环境');
  const {bytes,revision,total,files}=packClient(root,e);
  if(!apply)return {uploaded:false,revision,total,files};
  const send=payload=>remote('preview.source',payload);
  const {upload}=await send({action:'begin'});
  let index=0;
  const chunk=320*1024;
  for(let i=0;i<bytes.length;i+=chunk){
    const data=bytes.subarray(i,i+chunk).toString('base64');
    const {next}=await send({action:'part',upload,index,data});
    if(next!==++index)throw Error('源码传输中断');
  }
  return await send({action:'commit',upload,index,revision});
}
