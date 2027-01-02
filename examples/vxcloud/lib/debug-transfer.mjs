import {capacityStatus} from './cloud/capacity.mjs';
import path from 'node:path';
import {VxCloudError} from './config.mjs';
import {CloudError} from './cloud/errors.mjs';
import {checkpoint,manifest,validate,partBytes,transferLimit} from './cloud/transfer.mjs';

// Bound resident content to two 10 MiB objects per resource lane. Entries
// never replace authorization: owned() and version checks run on every read.
const downloads=new Map();
async function loadDownload(key,scope,record,service) {
  let entry=downloads.get(key);
  downloads.delete(key);
  if(!entry){
    if(downloads.size>=2)downloads.delete(downloads.keys().next().value);
    entry=service.readBlob(scope,record).then(bytes=>({bytes,meta:manifest(bytes,record.sha256)}));
  }
  downloads.set(key,entry);
  try { return await entry; }
  catch(error){
    if(downloads.get(key)===entry)downloads.delete(key);
    throw error;
  }
}
export async function transfer(ctx,config,claim,service,op,audit) {
  const db=ctx.runtime.db;
  const options={timeoutMs:config.databaseTimeoutMs};
  const scope={
    appId:claim.project,env:claim.env,identity:claim,driver:config.driver,
    check(){ if (Date.now()>=claim.expires) throw new VxCloudError('DEBUG_GRANT_INVALID',403); },
    query:(sql,params)=>db.query(sql,params,options),
    transaction:callback=>db.transaction(tx=>callback({...scope,
      query:(sql,params)=>tx.query(sql,params,options),
      execute:(sql,params)=>tx.execute(sql,params,options)
    }),options)
  };
  try {
    scope.check();
    if (op.action==='download' || op.action==='read') {
      const {record}=await service.owned(scope,op.fileID);
      if (Number(record.size_bytes)>transferLimit) throw new CloudError('FILE_TOO_LARGE');
      const key=JSON.stringify([claim.project,claim.env,claim.OPENID,op.fileID,record.object_key,record.sha256]);
      if (op.action==='read' && op.sha!==record.sha256) throw new CloudError('FILE_CHANGED');
      const {bytes,meta}=await loadDownload(key,scope,record,service);
      scope.check();
      if (op.action==='download') return meta.size<=partBytes ? {...meta,data:bytes.toString('base64')} : meta;
      const i=op.index;
      if (!Number.isInteger(i) || i<0 || i>=meta.parts.length) throw new CloudError('INVALID_PARAM');
      return {data:bytes.subarray(i*partBytes,(i+1)*partBytes).toString('base64')};
    }
    if (!['status','part','finish'].includes(op.action) || !op.meta) throw new CloudError('INVALID_PARAM');
    service.validatePath(op.cloudPath);
    validate(op.meta,service.maxFileBytes);
    const store=checkpoint(path.join(config.dataRoot,'relay-parts',claim.env),
      [claim.project,claim.env,claim.OPENID,op.cloudPath],op.meta,{replaceStale:true,existingOnly:op.action!=='status'});
    if (op.action==='status') return {missing:store.missing()};
    if (op.action==='part') {
      if (typeof op.data!=='string' || op.data.length>partBytes*4/3) throw new CloudError('INVALID_PARAM');
      store.save(op.index,Buffer.from(op.data,'base64'));
      return {};
    }
    // The storage service checks the whole digest before put. Keep per-part
    // checks here, avoiding a second 10 MiB hash on the shared resource lane.
    const fileContent=store.assemble({verifyWhole:false});
    try {
      const result=await audit('uploadFile',()=>service.uploadFile(scope,{cloudPath:op.cloudPath,fileContent},{expectedSha:op.meta.sha}));
      store.clear();
      return result;
    } catch(error) {
      // Rejected files are not resumable. Keep parts on transient/ambiguous failures.
      if(error.code==='STORAGE_CAPACITY_EXCEEDED' || error.code==='FILE_CHANGED')store.clear();
      throw error;
    }
  } catch (err) {
    if (capacityStatus(err.code))throw new VxCloudError(err.code,capacityStatus(err.code));
    if (err instanceof CloudError) throw new VxCloudError(err.code,err.code==='FILE_NOT_FOUND'?404:err.code==='FILE_TOO_LARGE'?413:409);
    throw err;
  }
}
