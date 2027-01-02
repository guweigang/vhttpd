import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {Worker} from 'node:worker_threads';
import {createHash,randomUUID} from 'node:crypto';
import {inspect} from './project.mjs';

// Snapshot the same files as deploy, once per invocation. A nested call sees
// the same revision even if the user saves a module during an async operation.
export async function invokeLocal({root='.',env='local',name,event,identity,requestId=randomUUID(),proxy}) {
  const {files} = inspect(root,undefined,{client:false});
  const revision = createHash('sha256').update(JSON.stringify(files)).digest('hex').slice(0,12);
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(),'vxcloud-local-'));
  let worker, timer;
  try {
    for (const file of files) {
      const target = path.join(tmp,file.path);
      fs.mkdirSync(path.dirname(target),{recursive:true});
      fs.writeFileSync(target,file.data_base64,'base64');
    }
    worker = new Worker(new URL('./invoke-worker.mjs',import.meta.url),{
      env:{},execArgv:[],stdout:true,stderr:true,resourceLimits:{maxOldGenerationSizeMb:96},
      workerData:{dir:path.join(tmp,'cloudfunctions'),env,name,event,identity,requestId,resources:!!proxy,
        origin:process.env.VXCLOUD_RELAY_URL,cacheRoot:path.join(os.homedir(),'.vxcloud','downloads')}
    });
    worker.stdout.pipe(process.stderr,{end:false});
    worker.stderr.pipe(process.stderr,{end:false});
    const result = await new Promise((resolve,reject)=>{
      timer = setTimeout(()=>reject(Object.assign(Error('FUNCTION_TIMEOUT'),{status:504})),proxy ? 27000 : 4200);
      worker.on('error',reject);
      worker.on('exit',()=>reject(Error('WORKER_EXIT')));
      worker.on('message',async msg=>{
        if (msg.operation && proxy) {
          const started = Date.now();
          try {
            const {result} = await proxy(msg.operation);
            worker.postMessage({id:msg.id,result});
          } catch (error) {
            console.error(error.message);
            const unknown = msg.operation.type==='transaction' && msg.operation.action==='commit';
            worker.postMessage({id:msg.id,error:error.code || (unknown ? 'TRANSACTION_COMMIT_UNKNOWN' : 'DEBUG_RESOURCE_FAILED')});
          } finally {
            if (msg.operation.type==='transfer' && process.env.VXCLOUD_TRANSFER_TIMING==='1')
              console.error('transfer-ms',msg.operation.action,msg.operation.index??'-',Date.now()-started);
          }
        } else if (msg.error) reject(Object.assign(Error(msg.error),{status:msg.status}));
        else resolve(msg.result);
      });
    });
    return {result,requestId,revision};
  } finally {
    clearTimeout(timer);
    if (worker) await worker.terminate();
    fs.rmSync(tmp,{recursive:true,force:true});
  }
}

export function directHandler(env,account,root,resource) {
  return async frame=>{
    let requestId = frame.id;
    try {
      const req = JSON.parse(frame.body);
      const name = /^\/functions\/([A-Za-z][\w-]{0,63})$/.exec(req.path)?.[1];
      if (!name || req.method!=='POST' || req.app_id!==env || req.account!==account) throw Error('DEBUG_SCOPE_MISMATCH');
      const grant = req.headers?.['x-vxcloud-grant'];
      if (!grant) throw Error('需要更新微信云服务端以支持直接运行');
      const {APPID,OPENID,UNIONID,env:bound,requestId:original} = JSON.parse(Buffer.from(grant.split('.')[0],'base64').toString());
      if (bound!==env || OPENID!==account) throw Error('DEBUG_SCOPE_MISMATCH');
      requestId = original || frame.id;
      const proxy = resource && (operation=>resource({env_id:env,grant,operation}));
      const {revision,...body} = await invokeLocal({root,env,name,event:JSON.parse(req.body),
        identity:{APPID,OPENID,UNIONID},requestId,proxy});
      console.log(JSON.stringify({request:requestId,name,revision,status:200}));
      return {status:200,body:JSON.stringify(body)};
    } catch (err) {
      console.error(requestId,err.message);
      const code = /^[A-Z_]+$/.test(err.message) ? err.message : 'LOCAL_FUNCTION_FAILED';
      return {status:err.status || 500,body:JSON.stringify({error:{code},requestId})};
    }
  };
}
