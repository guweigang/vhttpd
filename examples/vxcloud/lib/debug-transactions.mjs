import {beginCapacity,capacityStatus} from './cloud/capacity.mjs';
import {audited} from './operations.mjs';
import {randomUUID} from 'node:crypto';
import {createDatabase} from './cloud/database.mjs';
import {databaseOperation,unpack} from './cloud/proxy.mjs';
import {VxCloudError} from './config.mjs';

// The single vxcloud_debug lane owns these dbx leases. The native sweeper
// rolls back abandoned leases even if a JS timer or a carrier disappears.
const leases = new Map();
async function wire(tx,op,sql='',params=[]) {
  const host = globalThis.vhttpdHost;
  const timeout = tx.expires-Date.now();
  if (op!=='rollback' && timeout<=0) throw new VxCloudError('TRANSACTION_EXPIRED',409);
  const timer = setInterval(()=>host.database('__drain'),5);
  try {
    return JSON.parse(await host.database(JSON.stringify({
      op,sql,params,session_id:tx.session || '',timeout_ms:Math.max(1,timeout),request_id:tx.requestId
    })));
  } finally { clearInterval(timer); }
}
async function abort(tx) {
  leases.delete(tx.id);
  if (tx.session) {
    try { await wire(tx,'rollback'); } catch { /* dbx may already have aborted */ }
  }
}

export async function transactionOperation(ctx,config,claim,userId,operation) {
  const carrier = ctx.headers['x-vhttpd-relay-carrier-id'];
  if (!carrier) throw new VxCloudError('TRANSACTION_CARRIER_REQUIRED',403);
  const binding = JSON.stringify([carrier,userId,claim.project,claim.env,claim.OPENID,claim.requestId]);
  for (const [id,entry] of leases) if (entry.expires<=Date.now()) leases.delete(id);
  if (operation.action==='begin') {
    if (leases.size>=2 || [...leases.values()].some(t=>t.binding===binding)) throw new VxCloudError('TRANSACTION_BUSY',409);
    const tx = {id:randomUUID(),binding,requestId:claim.requestId,seq:0,expires:Math.min(claim.expires,Date.now()+5000)};
    leases.set(tx.id,tx);
    try {
      tx.session = (await wire(tx,'begin')).session_id;
      if (!tx.session) throw Error('missing dbx session');
      await wire(tx,'query','SET TRANSACTION ISOLATION LEVEL SERIALIZABLE');
      tx.verify=await beginCapacity({query:(sql,params)=>wire(tx,'query',sql,params)},
        [claim.project,claim.env],'database',config.databaseBytes);
      return {id:tx.id};
    } catch (err) {
      await abort(tx);
      throw new VxCloudError('TRANSACTION_BEGIN_FAILED',503);
    }
  }
  const tx = leases.get(operation.id);
  if (!tx || tx.binding!==binding || !tx.session) throw new VxCloudError('TRANSACTION_CLOSED',409);
  if (tx.busy || operation.seq!==tx.seq) throw new VxCloudError('TRANSACTION_SEQUENCE',409);
  tx.busy = true;
  tx.seq++;
  try {
    if (operation.action==='rollback') { await abort(tx); return {}; }
    if (operation.action==='commit') {
      await tx.verify?.();
      // Keep audit and writes in the same snapshot. A separate audit write
      // can conflict with the serializable transaction on PollyDB.
      await audited({execute:(sql,params)=>wire(tx,'execute',sql,params)},config,
        {env_id:claim.env,project_id:claim.project},userId,'relay',claim.requestId,
        'debug.write',{name:'transaction.commit'},async()=>({}));
      leases.delete(tx.id);
      try { await wire(tx,'commit'); }
      catch { throw new VxCloudError('TRANSACTION_COMMIT_UNKNOWN',502); }
      return {};
    }
    if (operation.action!=='step') throw new VxCloudError('INVALID_PARAM');
    const db = createDatabase({
      collectionAccess:config.collectionAccess,inTransaction:true,appId:claim.project,env:claim.env,driver:config.driver,
      documentLimitBytes:config.documentLimitBytes,
      query:(sql,params)=>wire(tx,'query',sql,params),
      execute:(sql,params)=>wire(tx,'execute',sql,params)
    },{throwOnNotFound:operation.options?.throwOnNotFound!==false});
    return await databaseOperation(db,unpack(operation.steps));
  } catch (err) {
    if (leases.has(tx.id)) await abort(tx);
    if (err instanceof VxCloudError) throw err;
    throw new VxCloudError(err.errCode || 'TRANSACTION_FAILED',capacityStatus(err.code)||409);
  } finally { tx.busy=false; }
}
