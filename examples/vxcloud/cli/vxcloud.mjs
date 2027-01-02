#!/usr/bin/env node
import {invokeLocal,directHandler} from './local.mjs';
import fs from 'node:fs';
import net from 'node:net';
import {once} from 'node:events';
import {parseArgs} from 'node:util';
import path from 'node:path';
import {inspect,migrate,locate} from './project.mjs';
import {connect} from './relay.mjs';

const print = value => console.log(JSON.stringify(value));
const help = `vxcloud 0.8.0-rc.2
  inspect [--root .] [--app 目录]              扫描函数依赖与小程序接入点
  migrate [--root .] [--app 目录] [--out 新目录]  默认仅预览，指定 --out 生成副本
  envs                                        查看环境
  deploy --env ID [--root .] [--apply] [--allow-delete]
  logs --env ID [--function NAME] [--request ID]  查询调用链
  logs --env ID --health [--watch]               查看额度或持续接收告警和恢复通知
  tasks --env ID [--id TASK_ID | --cursor CURSOR]
  tasks --env ID --action create --function NAME [--data '{}'] [--delay SEC --interval SEC | --cron EXPR --utc-offset MIN] [--retries 0..5] [--key KEY] --apply
  tasks --env ID --action pause|resume|retry|cancel --id TASK_ID --revision REV --apply
  rollback --env ID --release ID [--apply --from ID]   预检或切换代码版本
  releases --env ID                           版本列表
  run --function NAME [--data '{}'] [--root .]   离线单次运行
  debug --env ID --openid ID [--ttl 600] [--root .] [--resources]
  debug --env ID --openid ID --port PORT [--ttl 600]
远端操作需要 VXCLOUD_RELAY_URL 和 VXCLOUD_TOKEN。deploy 默认只预检。
默认直接运行本地云函数，保存即生效。--resources 允许读写真实云数据库和存储。--port 转发到本机 HTTP 服务。`;

function localHandler(env,account,port) {
  return async frame => {
    try {
      const req = JSON.parse(frame.body);
      if (req.app_id !== env || req.account !== account || req.method !== 'POST' ||
          !/^\/functions\/[A-Za-z][\w-]{0,63}$/.test(req.path)) throw Error();
      const response = await fetch('http://127.0.0.1:'+port+req.path,{
        method:'POST',body:req.body,redirect:'error',signal:AbortSignal.timeout(4000),
        headers:{'content-type':'application/json','x-vxcloud-request-id':frame.id}
      });
      let size = 0;
      const chunks = [];
      for await (const chunk of response.body) {
        size += chunk.length;
        if (size > 2097152) throw Error();
        chunks.push(chunk);
      }
      const body = Buffer.concat(chunks).toString('utf8');
      const data = JSON.parse(body);
      if (response.ok && !Object.hasOwn(data,'result')) throw Error();
      print({request:frame.id,path:req.path,status:response.status});
      return {status:response.status,body:JSON.stringify({...data,requestId:frame.id})};
    } catch {
      print({request:frame.id,error:'LOCAL_DEBUG_FAILED'});
      return {status:502,body:'{"error":{"code":"LOCAL_DEBUG_FAILED"}}'};
    }
  };
}

async function debug(conn,env,account,ttl) {
  const lease = await conn.rpc('debug/control',{action:'start',app_id:env,accounts:[account],ttl_ms:ttl*1000});
  if (!lease.active || !lease.lease_id) throw Error('接管未生效');
  let timer;
  const stop = new Promise(resolve => {
    process.once('SIGINT',()=>resolve('stop'));
    process.once('SIGTERM',()=>resolve('stop'));
    timer = setTimeout(()=>resolve('expired'),ttl*1000);
  });
  print({active:true,env,expires_ms:lease.expires_ms});
  const reason = await Promise.race([stop,conn.closed]);
  clearTimeout(timer);
  if (!reason) throw Error('联调断开，后续请求恢复云端执行。重新运行 debug 开启新会话');
  if (reason === 'stop') await conn.rpc('debug/control',{action:'stop',lease_id:lease.lease_id});
  print({active:false,reason});
}

async function main() {
  const {values:v,positionals:[cmd,...rest]} = parseArgs({allowPositionals:true,options:{
    ...Object.fromEntries(['request','cron','utc-offset','retries','action','id','revision','delay','interval','key','cursor','release','from','env','root','app','out','data','function','port','openid','ttl'].map(k=>[k,{type:'string'}])),
    watch:{type:'boolean'},health:{type:'boolean'},resources:{type:'boolean'},apply:{type:'boolean'},'allow-delete':{type:'boolean'},help:{type:'boolean'}
  }});
  if (!cmd || v.help) return console.log(help);
  if (rest.length || !['run','inspect','migrate','deploy','envs','logs','releases','rollback','tasks','debug','preview','preview-source'].includes(cmd)) throw Error(help);
  if(['preview','preview-source'].includes(cmd))
    throw Error('请在微信开发者工具中点击「预览」，通过 vxcloud logs 查看开发环境调用。');
  if (v.watch && !v.health) throw Error('--watch 需要 logs --health');
  if ((v.health || v.request!==undefined) && cmd!=='logs') throw Error('--health 和 --request 仅用于 logs');
  if (v.health && (v.function || v.request!==undefined)) throw Error('--health 不支持日志筛选');
  if (v.request!==undefined && (!v.request.trim() || v.request.length>128)) throw Error('请求 ID 无效');
  const env = v.env || process.env.VXCLOUD_ENV;
  if (v.resources && (cmd!=='debug' || v.port!==undefined)) throw Error('--resources 仅用于直接联调模式');
  if (v.out!==undefined && cmd!=='migrate') throw Error('--out 仅用于 migrate');
  if (v.app!==undefined && ['run','deploy','debug'].includes(cmd)) {
    const root=v.root || '.';
    v.root=path.resolve(root,locate(root,v.app));
  }
  if (cmd==='run') {
    if (!/^[A-Za-z][\w-]{0,63}$/.test(v.function || '')) throw Error('请指定 --function');
    const event = JSON.parse(v.data ?? '{}');
    if (!event || typeof event!=='object' || Array.isArray(event)) throw Error('--data 需要 JSON 对象');
    return print(await invokeLocal({root:v.root,env,name:v.function,event,
      identity:{APPID:'local',OPENID:v.openid || 'local',UNIONID:''}}));
  }
  if (cmd==='inspect') return print(inspect(v.root || '.',v.app).report);
  if (cmd==='migrate') return print(migrate(v.root || '.',v.app,v.out));
  const bundle = cmd==='deploy' && inspect(v.root || '.');
  if (cmd !== 'envs' && !/^env_[\w-]+$/.test(env)) throw Error('请指定 --env');
  if(cmd==='rollback'){
    if(!/^rel_[a-zA-Z0-9_-]+$/.test(v.release||'')) throw Error('请指定目标版本 --release');
    if(v.apply && !/^rel_[a-zA-Z0-9_-]+$/.test(v.from||'')) throw Error('请用 --from 指定预检时的当前版本');
  }
  let task;
  if(cmd==='tasks'){
    const action=v.action??'list';
    if(action==='list')task={action,task_id:v.id,cursor:v.cursor};
    else {
      if(!v.apply)throw Error('修改后台任务需要 --apply');
      if(action==='create'){
        if(!v.function)throw Error('请指定 --function');
        if(v.cron!==undefined&&!v.cron.trim())throw Error('Cron 表达式不能为空');
        if(v['utc-offset']!==undefined&&!v.cron)throw Error('--utc-offset 需与 --cron 一起使用');
        task={action:v.cron||Number(v.retries)?'schedule':'create',name:v.function,event:JSON.parse(v.data??'{}'),delay_sec:Number(v.delay??0),
          interval_sec:Number(v.interval??0),cron:v.cron??'',utc_offset:Number(v['utc-offset']??(v.cron?480:0)),
          max_retries:Number(v.retries??0),idempotency_key:v.key};
      }else{
        if(!['pause','resume','retry','cancel'].includes(action)||!v.id||!v.revision)
          throw Error('请检查 --action、--id 和 --revision');
        task={action,task_id:v.id,revision:v.revision};
      }
    }
  }
  const ttl = Number(v.ttl ?? 600), port = Number(v.port);
  if (cmd === 'debug' && ((v.port!==undefined && (!Number.isInteger(port) || port<1 || port>65535)) ||
      !Number.isInteger(ttl) || ttl<1 || ttl>900 || !/^[\w-]{1,128}$/.test(v.openid || ''))) {
    throw Error('需要单个 --openid、有效端口（可选）和 1–900 秒的 --ttl');
  }
  if (!process.env.VXCLOUD_RELAY_URL) throw Error('请设置 VXCLOUD_RELAY_URL');
  if (cmd==='debug' && !port) inspect(v.root || '.');
  if (cmd === 'debug' && port) {
    const socket = net.connect({host:'127.0.0.1',port});
    socket.setTimeout(2500,()=>socket.destroy(Error('timeout')));
    try { await once(socket,'connect'); }
    catch { throw Error('请先启动本机 HTTP 服务 127.0.0.1:'+port); }
    finally { socket.destroy(); }
  }
  const conn = await connect(process.env.VXCLOUD_RELAY_URL,process.env.VXCLOUD_TOKEN,
    cmd !== 'debug' ? undefined : port ? localHandler(env,v.openid,port) :
      directHandler(env,v.openid,v.root,v.resources && (body=>conn.rpc('workbench/remote/debug.resource',body))));
  const remote = (op,args={}) => conn.rpc('workbench/remote/'+op,{env_id:env,...args});
  try {
    if (cmd==='tasks')return print(await remote('tasks',task));
    if (cmd === 'debug') {
      if (!port) {
        const info = await remote('capabilities');
        if (!info.capabilities?.includes('debug.resource')) throw Error('请更新微信云服务端，或使用 --port 转发');
        if (v.resources && !['debug.transaction','debug.transfer'].every(c=>info.capabilities.includes(c))) {
          throw Error('服务端缺少事务或分片传输支持，请同步更新微信云应用后再开启 --resources');
        }
        if (v.resources) console.error('已允许本地云函数读写真实环境 '+env+'，写入不会自动回滚');
      }
      return await debug(conn,env,v.openid,ttl);
    }
    if(cmd==='rollback'){
      const plan=await remote('deploy.rollback.preview',{release_id:v.release});
      if(!v.apply)return print(plan);
      if(plan.previous_release_id!==v.from)throw Error('当前版本已变化，请重新预检');
      return print(await remote('deploy.rollback',{release_id:v.release,expected_release_id:v.from}));
    }
    if (cmd === 'logs') {
      if(v.watch){
        const {alertChanges}=await import(fs.existsSync(new URL('./pack-runtime.mjs',import.meta.url))?'../console/alerts.mjs':'./bundled/alerts.mjs');
        const changes=alertChanges();
        let closed=false;
        conn.closed.then(()=>{closed=true});
        for(;;){
          const {health}=await remote('logs.query',{health:true});
          if(!health)throw Error('服务端不支持健康检查');
          for(const event of changes(health.alerts))print({env_id:env,at:health.now,...event});
          await new Promise(resolve=>setTimeout(resolve,30000));
          if(closed)throw Error('Relay 已断开，告警监听停止');
        }
      }
      const result=await remote('logs.query',v.health?{health:true}:{function_name:v.function || '',request_id:v.request,limit:50});
      if ((v.health && !result.health) || (v.request && result.logs.some(l=>l.request_id!==v.request)))
        throw Error('服务端未支持本次查询，请升级微信云');
      return print(result);
    }
    if (cmd !== 'deploy') return print(await remote(cmd+'.list'));
    const preview = await remote('deploy.prepare',{files:bundle.files});
    print({...preview,issues:bundle.report.issues});
    if (!v.apply) return;
    if (preview.files.some(f=>f.action==='delete') && !v['allow-delete']) throw Error('会删除远端文件，请核对差异后加 --allow-delete');
    print(await remote('deploy.commit',{deployment_id:preview.deployment_id,note:'vxcloud CLI'}));
  } finally { conn.close(); }
}
main().catch(err=>{console.error(err.message); process.exitCode=1;});
