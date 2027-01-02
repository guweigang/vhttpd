import {usedBytes} from './cloud/capacity.mjs';
import {randomHex} from './crypto.mjs';
import {VxCloudError} from './config.mjs';
import {serializationAbort} from './cloud/serialization.mjs';

const minute = now => Math.floor(now / 60000) * 60000;
const enabled = config => config.callsPerMinute || config.eventBytesPerMinute;
const opts = config => ({timeoutMs:config.databaseTimeoutMs});
const partition = 'project_id=$1 AND env_id=$2';

async function current(db,keys,config) {
  return (await db.query('SELECT minute_ms,calls,event_bytes,revision FROM wcp_function_budget WHERE '+partition,
    keys,opts(config))).rows[0];
}

// One bounded row per environment. Only retry known write conflicts, never the function.
export async function admit(db,keys,bytes,config,clock=Date.now) {
  if (!enabled(config)) return;
  for (let attempt=0; attempt<6; attempt++) {
    try {
      const row = await current(db,keys,config);
      const window = minute(clock());
      if (row && Number(row.minute_ms)>window) break;
      const same = Number(row?.minute_ms)===window;
      const calls = (same ? Number(row.calls) : 0)+1;
      const size = (same ? Number(row.event_bytes) : 0)+bytes;
      if (config.callsPerMinute && calls>config.callsPerMinute)
        throw new VxCloudError('CALL_QUOTA_EXCEEDED',429);
      if (config.eventBytesPerMinute && size>config.eventBytesPerMinute)
        throw new VxCloudError('EVENT_QUOTA_EXCEEDED',429);
      const args = [...keys,String(window),String(calls),String(size),randomHex(16)];
      if (row) args.push(row.revision);
      const sql = row
        ? 'UPDATE wcp_function_budget SET minute_ms=$3,calls=$4,event_bytes=$5,revision=$6 WHERE '+partition+' AND revision=$7 RETURNING revision'
        : 'INSERT INTO wcp_function_budget (project_id,env_id,minute_ms,calls,event_bytes,revision) VALUES ($1,$2,$3,$4,$5,$6) ON CONFLICT (project_id,env_id) DO NOTHING RETURNING revision';
      if ((await db.query(sql,args,opts(config))).rows[0]?.revision===args[5]) return;
    } catch (error) {
      if (error instanceof VxCloudError) throw error;
      if (!serializationAbort(error)) break;
    }
    await new Promise(resolve=>setTimeout(resolve,2**attempt+Math.floor(Math.random()*8)));
  }
  throw new VxCloudError('QUOTA_UNAVAILABLE',503);
}

export function budgetSnapshot(row,config,now) {
  const start = minute(now);
  const active = Number(row?.minute_ms)===start;
  return {reset_ms:start+60000,calls:active?Number(row.calls):0,event_bytes:active?Number(row.event_bytes):0,
    calls_limit:config.callsPerMinute||0,event_bytes_limit:config.eventBytesPerMinute||0};
}

// env is resolved by requireOwnedEnv. Expose aggregates only, never event bodies.
export async function health(db,env,config,now=Date.now()) {
  const keys=[env.project_id,env.env_id];
  const row=enabled(config)?await current(db,keys,config):null;
  const budget=budgetSnapshot(row,config,now);
  const alerts=[];
  function check(code,value,threshold,level='error') {
    if (threshold && value>=threshold) alerts.push({code,value,threshold,level});
  }
  for(const kind of ['database','storage']){
    const limit=config[kind+'Bytes'];
    if(!limit)continue;
    budget[kind+'_bytes_limit']=limit;
    budget[kind+'_bytes']=await usedBytes(db,keys,kind,opts(config));
  }
  for (const key of ['calls','event_bytes','database_bytes','storage_bytes']) {
    const limit=budget[key+'_limit'];
    if(!limit)continue;
    check(key,budget[key],Math.ceil(limit*0.8),budget[key]>=limit?'error':'warning');
  }
  const since=now-300000;
  const count=async (where,extra=[])=>Number((await db.query(
    'SELECT count(*) AS total FROM wcp_function_logs WHERE env_id=$1 AND created_ms >= $2 AND '+where,
    [env.env_id,String(since),...extra],opts(config))).rows[0].total);
  check('rejected',await count('status=429'),1);
  check('errors',await count('status>=500'),config.alertErrors);
  if(config.slowMs) check('slow',await count('duration_ms >= $3',[String(config.slowMs)]),1,'warning');
  const failed=await db.query("SELECT count(*) AS total FROM wcp_tasks WHERE "+partition+" AND task_state IN ('unknown','failed')",keys,opts(config));
  check('tasks',Number(failed.rows[0].total),1);
  return {now,since,budget,alerts,slow_ms:config.slowMs};
}
