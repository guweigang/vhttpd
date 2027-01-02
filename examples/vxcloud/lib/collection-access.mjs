import {randomHex} from './crypto.mjs';
import {VxCloudError} from './config.mjs';

const where='project_id=$1 AND env_id=$2';
const single=where+' AND collection_name=$3';
const select='SELECT collection_name,access_mode,revision FROM wcp_collection_access WHERE ';

// Snapshot at invocation admission. Never trust rule data supplied by a client.
export async function collectionAccess(db,project,env,config) {
  const {rows}=await db.query(select+where,[project,env],{timeoutMs:config.databaseTimeoutMs});
  const modes=new Map(rows.map(row=>[row.collection_name,row.access_mode]));
  return collection=>modes.has(collection)?modes.get(collection):'write';
}

export async function accessSettings(db,params,options,change) {
  if(!change){
    const {rows}=await db.query(select+single,params,options);
    return {mode:rows[0]?.access_mode??'write',revision:rows[0]?.revision??''};
  }
  const {mode,revision}=change;
  if(!['read','write','deny'].includes(mode)||typeof revision!=='string') throw new VxCloudError('INVALID_PARAM',400);
  const next=randomHex(16);
  const args=[...params,mode,next];
  const sql=revision
    ? 'UPDATE wcp_collection_access SET access_mode=$4,revision=$5 WHERE '+single+' AND revision=$6'
    : 'INSERT INTO wcp_collection_access (project_id,env_id,collection_name,access_mode,revision) VALUES ($1,$2,$3,$4,$5) ON CONFLICT (project_id,env_id,collection_name) DO NOTHING';
  const result=await db.query(sql+' RETURNING revision',revision?[...args,revision]:args,options);
  if(result.rows[0]?.revision!==next) throw new VxCloudError('RESOURCE_CHANGED',409);
  return {mode,revision:next};
}
