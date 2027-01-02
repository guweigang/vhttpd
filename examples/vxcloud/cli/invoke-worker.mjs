import fs from 'node:fs';
import {parentPort,workerData} from 'node:worker_threads';

const root = fs.existsSync(new URL('./pack-runtime.mjs',import.meta.url)) ? '../lib/cloud/' : './bundled/';
const {loadFunctions} = await import(root+'loader.mjs');
const {createCloudInvoker} = await import(root+'runtime.mjs');
const {proxyAdapters} = await import(root+'proxy.mjs');
const {CloudError} = await import(root+'errors.mjs');

const pending = new Map();
let seq = 0;
parentPort.on('message',({id,result,error})=>{
  const task = pending.get(id);
  if (!task) return;
  pending.delete(id);
  if (error) task.reject(new CloudError(error));
  else task.resolve(result);
});
function request(operation) {
  if (!workerData.resources) throw new CloudError('NOT_SUPPORTED','云资源未连接，请使用 debug --resources');
  return new Promise((resolve,reject)=>{
    const id = ++seq;
    pending.set(id,{resolve,reject});
    parentPort.postMessage({id,operation});
  });
}
const {dir,env,name,event,identity,requestId} = workerData;
try {
  const invoke = createCloudInvoker(loadFunctions(dir),env,{...proxyAdapters(request,{
    cacheRoot:workerData.cacheRoot,origin:workerData.origin,
    progress:(method,n,total)=>console.error(requestId,method,n+'/'+total)
  }),onError:err=>console.error(name,err.message)});
  const result = await invoke(name,event,identity,{requestId,laneId:'local'},{
    functionTimeoutMs:workerData.resources ? 25000 : 3500,bodyLimitBytes:262144,resultLimitBytes:1048576
  });
  parentPort.postMessage({result});
} catch (err) {
  parentPort.postMessage({error:err.code || 'LOCAL_FUNCTION_FAILED',status:err.status || 500});
}
