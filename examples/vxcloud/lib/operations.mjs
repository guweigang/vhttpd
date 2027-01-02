import {retryDatabase} from './cloud/serialization.mjs';
import {randomHex} from './crypto.mjs';
import {requireOwnedEnv} from './control-plane.mjs';
import {VxCloudError} from './config.mjs';
import {backupAction, captureAutomatic, verifyAutomatic} from './backups.mjs';

const hour = 3600000;
const defaults = {intervalHours:0,keepCount:7,keepDays:30};
const options = config => ({timeoutMs:config.databaseTimeoutMs});
const reason = e => e instanceof VxCloudError && /^[A-Z_]{1,64}$/.test(e.code) ? e.code : 'INTERNAL_ERROR';

function subject(action, body) {
  if (action === 'policy.set') return [body.intervalHours,body.keepCount,body.keepDays].every(Number.isInteger)
    ? 'interval=' + body.intervalHours + 'h keep=' + body.keepCount + ' days=' + body.keepDays : '';
  const parts = [];
  if (['read','create','update','remove','import','export'].includes(action)) parts.push(body.collection,body.id);
  if (['preview','restore','discard','backup.prune'].includes(action)) parts.push(body.id,body.mode);
  if (['download','delete'].includes(action)) parts.push(body.fileID);
  if (['publish','invoke','debug.write'].includes(action)) parts.push(body.name);
  if (action === 'deploy') parts.push(body.deployment_id);
  if (action === 'access-set') parts.push(body.collection,body.mode);
  if (action.startsWith('task.')) parts.push(body.task_id,body.name);
  if (action === 'rollback') parts.push(body.release_id);
  if (Array.isArray(body.rows)) parts.push('rows=' + body.rows.length);
  return parts.filter(x => typeof x === 'string' && /^[a-zA-Z0-9_:/=.-]{1,160}$/.test(x)).join(' · ').slice(0,256);
}

// Start before the mutation. If finalization fails, an unresolved audit record
// is preferable to falsely reporting the committed operation as a failure.
export async function audited(db,config,env,actor,channel,requestId,action,body,work) {
  const event = 'evt_' + randomHex(12);
  await retryDatabase(()=>db.execute(`INSERT INTO wcp_operation_audit
    (event_id,env_id,project_id,actor_id,channel,action,target,request_id,outcome,created_ms)
    VALUES ($1,$2,$3,$4,$5,$6,$7,$8,'pending',$9)`,
    [event,env.env_id,env.project_id,actor,channel,action,subject(action,body),String(requestId || '').slice(0,128),String(Date.now())],options(config)));
  let error = '', target = subject(action,body);
  try {
    const result = await work();
    if (['backup','backup.auto'].includes(action) && result?.id) target = result.id;
    if (action === 'create' && result?.id) target = body.collection + ' · ' + result.id;
    if (action === 'upload' && result?.fileID) target = result.fileID;
    if (['publish','deploy'].includes(action) && result?.release_id) target = result.release_id;
    return result;
  } catch (e) {
    error = reason(e);
    throw e;
  } finally {
    try {
      await retryDatabase(()=>db.execute('UPDATE wcp_operation_audit SET outcome=$1,error_code=$2,target=$3 WHERE event_id=$4',
        [error ? 'failed' : 'ok',error,target,event],options(config)));
    } catch { console.error('[vxcloud] unresolved audit',event); }
  }
}

export async function auditEnvironment(ctx,config,userId,channel,action,body,work) {
  const db = ctx.runtime.db;
  const env = await requireOwnedEnv(db,userId,body.env_id,config);
  return audited(db,config,env,userId,channel,ctx.runtime.requestId,action,body,work);
}

export async function auditPage(db,env,body,config) {
  const params = [env.project_id,env.env_id];
  let where = 'project_id=$1 AND env_id=$2';
  if (body.channel) {
    if (!['console','relay','scheduler'].includes(body.channel)) throw new VxCloudError('INVALID_CHANNEL');
    where += ' AND channel=$' + params.push(body.channel);
  }
  if (body.before) {
    if (!Number.isSafeInteger(body.before.time) || !/^evt_[a-f0-9]{24}$/.test(body.before.id)) throw new VxCloudError('INVALID_CURSOR');
    const time = params.push(String(body.before.time)), id = params.push(body.before.id);
    where += ` AND (created_ms < $${time} OR (created_ms = $${time} AND event_id < $${id}))`;
  }
  const {rows} = await db.query(`SELECT event_id,actor_id,channel,action,target,request_id,outcome,error_code,created_ms
    FROM wcp_operation_audit WHERE ${where} ORDER BY created_ms DESC,event_id DESC LIMIT 21`,params,options(config));
  const items = rows.slice(0,20), last = items[items.length-1];
  return {items,next:rows.length > 20 ? {time:Number(last.created_ms),id:last.event_id} : null};
}

export async function policy(db,env,body,config,save = false) {
  const now = Date.now(), id = env.env_id;
  if (save) {
    const {intervalHours,keepCount,keepDays} = body;
    if (![0,1,6,12,24,168].includes(intervalHours) ||
        !Number.isInteger(keepCount) || keepCount < 1 || keepCount > 100 ||
        !Number.isInteger(keepDays) || keepDays < 0 || keepDays > 365) throw new VxCloudError('INVALID_POLICY');
    await db.transaction(async tx => {
      await tx.execute(`INSERT INTO wcp_backup_policies (env_id,interval_hours,keep_count,keep_days,next_ms)
        VALUES ($1,0,7,30,0) ON CONFLICT (env_id) DO NOTHING`,[id],options(config));
      const current = (await tx.query('SELECT interval_hours,next_ms,lease_until FROM wcp_backup_policies WHERE env_id=$1 FOR UPDATE',[id],options(config))).rows[0];
      if (Number(current.lease_until) > now) throw new VxCloudError('BACKUP_RUNNING',409);
      const next = !intervalHours ? 0 : Number(current.interval_hours) === intervalHours ? Number(current.next_ms) : now;
      await tx.execute("UPDATE wcp_backup_policies SET interval_hours=$1,keep_count=$2,keep_days=$3,next_ms=$4,lease_id='',lease_until=0 WHERE env_id=$5",
        [intervalHours,keepCount,keepDays,next,id].map(String),options(config));
    },options(config));
  }
  const row = (await db.query(`SELECT interval_hours,keep_count,keep_days,next_ms,lease_until,last_success_ms,last_error
    FROM wcp_backup_policies WHERE env_id=$1`,[id],options(config))).rows[0];
  return row ? {intervalHours:Number(row.interval_hours),keepCount:Number(row.keep_count),keepDays:Number(row.keep_days),
    next:Number(row.next_ms),running:Number(row.lease_until)>now,lastSuccess:Number(row.last_success_ms),error:row.last_error} : {...defaults};
}

export function expiredSnapshots(items,policy,now) {
  const automatic = items.filter(item=>item.automatic && !item.damaged).sort((a,b)=>b.created-a.created);
  return automatic.filter((item,index)=>index > 0 && (index >= policy.keepCount ||
    (policy.keepDays > 0 && item.created < now-policy.keepDays*24*hour)));
}

// One due environment per tick. The lease survives JS lane changes and restarts.
export async function runBackupTick(db,config,runtime) {
  const now = Date.now(), opts = options(config), lease = 'job_' + randomHex(12);
  const due = (await db.query(`SELECT env_id,next_ms,interval_hours,keep_count,keep_days FROM wcp_backup_policies
    WHERE interval_hours > 0 AND next_ms <= $1 AND lease_until <= $1 ORDER BY next_ms,env_id LIMIT 1`,[String(now)],opts)).rows[0];
  if (!due) return;
  const claimed = await db.query(`UPDATE wcp_backup_policies SET lease_id=$1,lease_until=$2
    WHERE env_id=$3 AND next_ms=$4 AND lease_until <= $5 AND interval_hours > 0
    RETURNING env_id,interval_hours,keep_count,keep_days`,
    [lease,String(now+300000),due.env_id,String(due.next_ms),String(now)],opts);
  if (!claimed.rows.length) return;
  const rule = claimed.rows[0];
  let error = '', success = false;
  try {
    const env = (await db.query("SELECT env_id,project_id FROM wcp_envs WHERE env_id=$1 AND status='active'",[due.env_id],opts)).rows[0];
    if (!env) throw new VxCloudError('ENV_NOT_FOUND',404);
    const keys = [env.project_id,env.env_id];
    const call = (op,data={})=>backupAction(op,data,db,keys,opts,config);
    const audit = (action,data,work)=>audited(db,config,env,'system','scheduler',lease,action,data,work);
    const existing = (await call('backups')).items.find(x=>x.automatic && x.scheduledFor === Number(due.next_ms));
    const snapshot = existing || await audit('backup.auto',{},()=>captureAutomatic(
      db,keys,opts,config,runtime.storageForEnvironment(...keys),Number(due.next_ms)));
    verifyAutomatic(config,keys,snapshot.id);
    success = true;
    const items = (await call('backups')).items;
    if (!items.some(item=>item.id===snapshot.id && item.automatic)) throw new VxCloudError('BACKUP_DAMAGED',409);
    const expired = expiredSnapshots(items,{keepCount:Number(rule.keep_count),keepDays:Number(rule.keep_days)},now);
    for (const {id} of expired) {
      if (id === snapshot.id) continue;
      const valid = await db.query('SELECT env_id FROM wcp_backup_policies WHERE env_id=$1 AND lease_id=$2 AND lease_until > $3',
        [env.env_id,lease,String(Date.now())],opts);
      if (!valid.rows.length) throw new VxCloudError('LEASE_EXPIRED',409);
      await audit('backup.prune',{id},()=>call('discard',{id}));
    }
  } catch (e) {
    error = reason(e);
    console.error('[vxcloud] backup job',lease,error);
  }
  const finished = Date.now();
  await db.execute(`UPDATE wcp_backup_policies SET lease_id='',lease_until=0,next_ms=$1,last_error=$2` +
    (success ? ',last_success_ms=$3 WHERE env_id=$4 AND lease_id=$5' : ' WHERE env_id=$3 AND lease_id=$4'),
    [String(finished + (success ? Number(rule.interval_hours)*hour : 900000)),error,...(success ? [String(finished)] : []),due.env_id,lease],opts);
}

export async function resourceUsage(db,env,config) {
  const keys = [env.project_id,env.env_id], opts = options(config), now = Date.now();
  const one = async (sql,params=keys) => (await db.query(sql,params,opts)).rows[0] || {};
  const docs = await one('SELECT count(*) AS total, sum(octet_length(body::text)) AS bytes FROM wcf_documents WHERE app_id=$1 AND env_id=$2');
  const files = await one('SELECT count(*) AS total, sum(size_bytes) AS bytes FROM wcf_files WHERE app_id=$1 AND env_id=$2');
  const versions = await one('SELECT count(*) AS total FROM wcp_releases WHERE env_id=$1',[env.env_id]);
  const release = env.active_release_id ? await one('SELECT manifest_json FROM wcp_releases WHERE env_id=$1 AND release_id=$2',
    [env.env_id,env.active_release_id]) : {};
  const manifest = typeof release.manifest_json === 'string' ? JSON.parse(release.manifest_json) : release.manifest_json;
  const since = now-24*hour;
  const calls = await one('SELECT count(*) AS total, sum(duration_ms) AS duration FROM wcp_function_logs WHERE env_id=$1 AND created_ms >= $2',[env.env_id,String(since)]);
  const errors = await one('SELECT count(*) AS total FROM wcp_function_logs WHERE env_id=$1 AND created_ms >= $2 AND status >= 400',[env.env_id,String(since)]);
  const {items} = await backupAction('backups',{},db,keys,opts,config);
  const valid = items.filter(x=>!x.damaged);
  return {now,since,functions:manifest?.functions?.length || 0,codeBytes:Number(manifest?.total_bytes || 0),
    releases:Number(versions.total || 0),documents:Number(docs.total),documentBytes:Number(docs.bytes||0),files:Number(files.total),fileBytes:Number(files.bytes||0),
    calls:Number(calls.total),durationMs:Number(calls.duration||0),errors:Number(errors.total),
    backups:valid.length,automatic:valid.filter(x=>x.automatic).length,damaged:items.length-valid.length,
    backupBytes:valid.reduce((sum,x)=>sum+x.bytes,0)};
}
