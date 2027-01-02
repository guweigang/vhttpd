// Only SDK operations cross the relay. SQL and storage paths stay on the server.
import {methods} from './openapi.mjs';
import {checkpoint,manifest,validate,digest,partBytes,transferLimit} from './transfer.mjs';
import {command,describeCommand} from './database.mjs';
import {CloudError,invalid,unsupported,record,jsonValue,fullDocument} from './errors.mjs';

const chain = ['collection','doc','where','orderBy','limit','skip'];
const terminal = ['get','count','add','set','update','remove'];
const storage = ['uploadFile','downloadFile','getTempFileURL','deleteFile','getProfileAvatarURL'];
export const maxProxyFile = transferLimit;

// Never retry finish, commit or business code.
async function transferParts(missing,work) {
  // Backpressure per transfer keeps other tenants off the queue deadline.
  for(const index of missing)await work(index);
}

// Reserved $ keys cannot occur in normal document data. Decode only after
// crossing the transport, before passing values to the standard SDK validators.
function pack(value,depth=0) {
  if (depth>32) invalid('expression too deep');
  const op = describeCommand(value);
  if (op) return {$command:op.kind,operand:pack(op.kind==='remove' ? null : op.value,depth+1)};
  if (Array.isArray(value)) return value.map(item=>pack(item,depth+1));
  // Reject undefined and non-JSON values before stringify can silently
  // drop a filter, broadening a mutation to the whole collection.
  if (!record(value)) return jsonValue(value);
  return Object.fromEntries(Object.entries(value).map(([k,v])=>{
    if (k.startsWith('$') || ['__proto__','constructor','prototype'].includes(k)) invalid('reserved key');
    return [k,pack(v,depth+1)];
  }));
}
export function unpack(value,depth=0) {
  if (depth>32) invalid('expression too deep');
  if (Array.isArray(value)) return value.map(v=>unpack(v,depth+1));
  if (!record(value)) return value;
  if (Object.hasOwn(value,'$command')) {
    const kind = value.$command;
    if (typeof kind !== 'string' || !Object.hasOwn(command,kind)) invalid('unknown command');
    return command[kind](unpack(value.operand,depth+1));
  }
  return Object.fromEntries(Object.entries(value).map(([k,v])=>[k,unpack(v,depth+1)]));
}

export function proxyAdapters(request,{cacheRoot,origin,progress}={}) {
  function database(scope,options,tx) {
    const submit = steps => {
      const [action,write] = steps.at(-1);
      if (['add','set'].includes(action) && record(write?.data)) {
        steps.at(-1)[1] = {...write, data:fullDocument(write.data)};
      }
      scope.check();
      if (!tx) {
        if (scope.transactions) unsupported('use transaction.collection');
        return scope.track(()=>request({type:'database',options,steps:pack(steps)}));
      }
      if (tx.closed) throw new CloudError('INVOCATION_CLOSED');
      const packed = pack(steps);
      const result = tx.tail.then(()=>tx.send('step',{steps:packed,options}));
      tx.tail = result;
      result.catch(()=>{});
      return result;
    };
    const ref = steps => Object.freeze(Object.fromEntries([
      ...chain.slice(1).map(method=>[method,(...args)=>ref([...steps,[method,...args]])]),
      ...terminal.map(method=>[method,(...args)=>submit([...steps,[method,...args]])])
    ]));
    function runTransaction(callback) {
      if (tx || scope.transactions) unsupported('nested transaction');
      if (typeof callback!=='function') invalid('transaction callback required');
      return scope.track(async ()=>{
        scope.transactions++;
        let current;
        try {
          const {id} = await request({type:'transaction',action:'begin'});
          let seq = 0;
          current = {tail:Promise.resolve(),send:(action,extra={})=>request({
            type:'transaction',action,id,seq:seq++,...extra
          })};
          const result = await callback(database(scope,options,current));
          current.closed=true;
          await current.tail;
          scope.check();
          current.committing=true;
          await current.send('commit');
          return result;
        } catch (error) {
          if (current && !current.committing) {
            current.closed=true;
            await current.tail.catch(()=>{});
            try { await current.send('rollback'); } catch {}
          }
          throw error;
        } finally { scope.transactions--; }
      },false);
    }
    return Object.freeze({command,collection:name=>ref([['collection',name]]),runTransaction,
      startTransaction(){unsupported('startTransaction; use runTransaction');},
      serverDate(options){scope.check(); if (options!==undefined) unsupported('serverDate options'); return new Date();},createCollection(){unsupported('createCollection');}});
  }
  const service = Object.fromEntries(storage.map(method=>[method,async (scope,input)=>{
    if (scope.transactions) unsupported('storage inside a transaction');
    if (method==='uploadFile') {
      let bytes = input.fileContent;
      if (bytes?.[Symbol.asyncIterator]) {
        const chunks = [];
        let size = 0;
        for await (const chunk of bytes) {
          if (!(chunk instanceof Uint8Array)) invalid('file content');
          if ((size+=chunk.length)>maxProxyFile) throw new CloudError('FILE_TOO_LARGE');
          chunks.push(chunk);
        }
        bytes = Buffer.concat(chunks);
      }
      if (!(bytes instanceof Uint8Array)) invalid('file content');
      if (bytes.length>maxProxyFile) throw new CloudError('FILE_TOO_LARGE');
      bytes=Buffer.from(bytes);
      if (bytes.length>partBytes) {
        const meta=manifest(bytes);
        const send=(action,fields={})=>request({type:'transfer',action,cloudPath:input.cloudPath,meta,...fields});
        const {missing}=await send('status');
        let complete=meta.parts.length-missing.length;
        progress?.(method,complete,meta.parts.length);
        await transferParts(missing,async index=>{
          scope.check();
          const data=bytes.subarray(index*partBytes,(index+1)*partBytes).toString('base64');
          await send('part',{index,data});
          progress?.(method,++complete,meta.parts.length);
        });
        scope.check();
        return send('finish');
      }
      input = {...input,fileContent:bytes.toString('base64')};
    }
    if (method==='downloadFile') {
      const {fileID}=input;
      const meta=await request({type:'transfer',action:'download',fileID});
      validate(meta);
      let fileContent;
      if (typeof meta.data==='string') {
        fileContent=Buffer.from(meta.data,'base64');
        if (fileContent.length!==meta.size || digest(fileContent)!==meta.sha) throw new CloudError('FILE_CORRUPTED');
      } else {
        const store=checkpoint(cacheRoot,[origin,scope.env,scope.identity.OPENID,fileID],meta);
        const missing=store.missing();
        let complete=meta.parts.length-missing.length;
        progress?.(method,complete,meta.parts.length);
        await transferParts(missing,async index=>{
          scope.check();
          const part=await request({type:'transfer',action:'read',fileID,index,sha:meta.sha});
          store.save(index,Buffer.from(part.data,'base64'));
          progress?.(method,++complete,meta.parts.length);
        });
        fileContent=store.assemble();
        store.clear();
      }
      return {fileContent,statusCode:200,errMsg:'downloadFile:ok'};
    }
    return request({type:'storage',method,input});
  }]));
  async function openApi(scope, method, input) {
    const result = await request({type:'openapi', method, input:pack(input)});
    if (Number.isInteger(result?.wechatError)) {
      const error = new CloudError('WECHAT_REJECTED');
      error.errCode = result.wechatError;
      throw error;
    }
    if (method === 'wxacode.get') return {buffer:Buffer.from(result.base64,'base64')};
    return result;
  }
  return {database,storage:service,openApi};
}

export async function resourceOperation(cloud,operation) {
  cloud.init();
  if (operation.type==='database') {
    return databaseOperation(cloud.database(operation.options),operation.steps);
  }
  const {method,input} = operation;
  if (operation.type === 'openapi') {
    if (!methods.includes(method) || !record(input)) invalid('invalid OpenAPI operation');
    const [group, action] = method.split('.');
    try {
      const result = await cloud.openapi[group][action](input);
      return method === 'wxacode.get' ? {base64:result.buffer.toString('base64')} : result;
    } catch (error) {
      if (error.code === 'WECHAT_REJECTED' && Number.isInteger(error.errCode)) return {wechatError:error.errCode};
      throw error;
    }
  }
  if (operation.type!=='storage' || !storage.includes(method) || !record(input)) invalid('invalid storage method');
  if (method==='uploadFile') {
    if (typeof input.fileContent!=='string') invalid('file content');
    const bytes = Buffer.from(input.fileContent,'base64');
    if (bytes.length>512*1024) throw new CloudError('FILE_TOO_LARGE');
    if (bytes.toString('base64')!==input.fileContent) invalid('invalid base64');
    input.fileContent = bytes;
  }
  const result = await cloud[method](input);
  if (method==='downloadFile') {
    if (result.fileContent.length>512*1024) throw new CloudError('FILE_TOO_LARGE');
    return {...result,fileContent:result.fileContent.toString('base64')};
  }
  return result;
}

export async function databaseOperation(ref,steps) {
  if (!Array.isArray(steps) || steps.length<2 || steps.length>32) invalid('invalid steps');
  for (const [i,step] of steps.entries()) {
    if (!Array.isArray(step)) invalid('invalid step');
    const [method,...args] = step;
    const allowed = i===0 ? ['collection'] : i===steps.length-1 ? terminal : chain.slice(1);
    if (!allowed.includes(method)) invalid('invalid method');
    ref = ref[method](...args);
  }
  return ref;
}
