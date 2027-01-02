import {randomUUID} from 'node:crypto';
import {CloudError} from './errors.mjs';

const sql = {
  database:'SELECT sum(octet_length(body::text)) AS bytes FROM wcf_documents WHERE app_id=$1 AND env_id=$2',
  storage:'SELECT sum(size_bytes) AS bytes FROM wcf_files WHERE app_id=$1 AND env_id=$2'
};

export async function usedBytes(db,keys,kind,options) {
  const {rows}=await db.query(sql[kind],keys,options);
  const value=rows[0]?.bytes;
  const bytes=value===null?0:Number(value);
  if(!Number.isSafeInteger(bytes)||bytes<0)throw new CloudError('CAPACITY_UNAVAILABLE');
  return bytes;
}

// A real write through the same session also creates a write conflict on
// snapshot-isolated engines. Always acquire database before storage on restore.
export async function beginCapacity(tx,keys,kind,limit,options) {
  if(!limit)return;
  const revision=randomUUID();
  const lock=await tx.query(`INSERT INTO wcp_capacity_guard (project_id,env_id,kind,revision)
    VALUES ($1,$2,$3,$4) ON CONFLICT (project_id,env_id,kind) DO UPDATE SET revision=$4
    RETURNING revision`,[...keys,kind,revision],options);
  if(lock.rows[0]?.revision!==revision)throw new CloudError('CAPACITY_UNAVAILABLE');
  const before=await usedBytes(tx,keys,kind,options);
  return async ()=>{
    const after=await usedBytes(tx,keys,kind,options);
    if(after>limit && after>before)throw new CloudError(kind==='database'?'DATABASE_CAPACITY_EXCEEDED':'STORAGE_CAPACITY_EXCEEDED');
  };
}

export function capacityStatus(code){
  if(code==='CAPACITY_UNAVAILABLE')return 503;
  if(code==='DATABASE_CAPACITY_EXCEEDED'||code==='STORAGE_CAPACITY_EXCEEDED')return 429;
}
