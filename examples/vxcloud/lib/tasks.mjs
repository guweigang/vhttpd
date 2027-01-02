import fs from 'node:fs';
import path from 'node:path';
import {retryDatabase,serializationAbort} from './cloud/serialization.mjs';
import {nextCron} from './cron.mjs';
import {VxCloudError,assertIdentifier} from './config.mjs';
import {requireOwnedEnv} from './control-plane.mjs';
import {audited} from './operations.mjs';
import {randomHex,sha256Hex,encryptSecret,decryptSecret} from './crypto.mjs';
import {record,encode} from './cloud/errors.mjs';

const partition='project_id=$1 AND env_id=$2';
const key=partition+' AND task_id=$3';
const fields='task_id,function_name,release_id,task_state,interval_sec,due_ms,created_ms,updated_ms,revision,attempts,last_request,last_error,cron_expr,utc_offset,max_retries,retry_count,scheduled_ms,started_ms,wait_ms,duration_ms';
const options=config=>({timeoutMs:config.databaseTimeoutMs});
const changed=()=>new VxCloudError('TASK_CHANGED',409);
const invalid=()=>new VxCloudError('INVALID_TASK',400);
const revision=()=>randomHex(16);
const aad=keys=>'task:'+keys.join(':');
const transitions={pause:{queued:'paused'},resume:{paused:'queued'},retry:{failed:'queued'},
  cancel:{queued:'cancelled',paused:'cancelled',failed:'cancelled',unknown:'cancelled'}};

export function nextDue(due,seconds,now) {
  if (!seconds) return 0;
  const period=seconds*1000;
  return due+Math.max(1,Math.floor((now-due)/period)+1)*period;
}

function spec(body,config) {
  const {name,event={},delay_sec=0,interval_sec=0,idempotency_key,cron='',utc_offset=cron?480:0,max_retries=0}=body;
  if(typeof cron!=='string'||(cron && (delay_sec || interval_sec))||(!cron && utc_offset!==0)
      || !Number.isInteger(max_retries)||max_retries<0||max_retries>5)throw invalid();
  if(typeof name!=='string'||!/^[A-Za-z][A-Za-z0-9_-]{0,63}$/.test(name)||!record(event)
      ||!Number.isInteger(delay_sec)||delay_sec<0||delay_sec>31536000
      ||!Number.isInteger(interval_sec)||(interval_sec!==0&&(interval_sec<60||interval_sec>31536000))
      ||(idempotency_key!==undefined&&(typeof idempotency_key!=='string'||!/^[a-zA-Z0-9_-]{1,96}$/.test(idempotency_key)))) throw invalid();
  let payload;
  try { payload=encode(event,Math.min(16384,config.bodyLimitBytes),true); } catch { throw invalid(); }
  return {name,payload,delay_sec,interval_sec,idempotency_key,cron,utc_offset,max_retries};
}

export async function manageTasks(ctx,config,userId,channel,body) {
  const db=ctx.runtime.db,opts=options(config);
  const env=await requireOwnedEnv(db,userId,body.env_id,config);
  if(env.status!=='active') throw new VxCloudError('ENV_NOT_FOUND',404);
  // An older service rejects this action instead of silently dropping cron/retry fields.
  const advanced=body.action==='schedule';
  if(advanced&&!body.cron&&!body.max_retries)throw invalid();
  const keys=[env.project_id,env.env_id], action=advanced?'create':body.action;
  if(action==='list'){
    const args=[...keys];
    let condition='';
    if(body.task_id){
      assertIdentifier(body.task_id,'task_id');
      condition=' AND task_id=$3';
      args.push(body.task_id);
    }else if(body.cursor){
      const match=/^(\d{1,15}):(tsk_[a-f0-9]{32})$/.exec(body.cursor);
      if(!match)throw invalid();
      condition=' AND (created_ms<$3 OR (created_ms=$3 AND task_id>$4))';
      args.push(match[1],match[2]);
    }
    const {rows}=await db.query('SELECT '+fields+' FROM wcp_tasks WHERE '+partition+condition+
      ' ORDER BY created_ms DESC,task_id LIMIT 21',args,opts);
    return {items:rows.slice(0,20),next:rows.length>20?rows[19].created_ms+':'+rows[19].task_id:''};
  }
  if(action!=='create'&&!Object.hasOwn(transitions,action)) throw invalid();
  const input=action==='create'?spec(body,config):null;
  const id=input?'tsk_'+(input.idempotency_key?sha256Hex(JSON.stringify([...keys,input.idempotency_key])).slice(0,32):revision()):body.task_id;
  assertIdentifier(id,'task_id');
  keys.push(id);
  return audited(db,config,env,userId,channel,ctx.runtime.requestId,'task.'+action,{task_id:id,name:input?.name},async()=>{
    const now=Date.now();
    if(input){
      const {name,payload,delay_sec,interval_sec,cron,utc_offset,max_retries}=input;
      const due=String(cron?nextCron(cron,utc_offset,now):now+delay_sec*1000);
      const release=env.active_release_id;
      if(!release)throw new VxCloudError('ENV_NOT_DEPLOYED',409);
      const rel=(await db.query('SELECT manifest_json FROM wcp_releases WHERE env_id=$1 AND release_id=$2',
        [env.env_id,release],opts)).rows[0];
      const manifest=typeof rel?.manifest_json==='string'?JSON.parse(rel.manifest_json):rel?.manifest_json;
      if(!manifest?.functions?.includes(name))throw new VxCloudError('FUNCTION_NOT_FOUND',404);
      const signature=[name,release,payload,delay_sec,interval_sec];
      if(cron||max_retries)signature.push(cron,utc_offset,max_retries);
      const hash=sha256Hex(JSON.stringify(signature));
      const cipher=encryptSecret(payload,config.masterKey,aad(keys));
      const result=await retryDatabase(()=>db.query(`INSERT INTO wcp_tasks
        (project_id,env_id,task_id,function_name,release_id,payload_enc,spec_hash,task_state,interval_sec,due_ms,created_ms,updated_ms,revision,cron_expr,utc_offset,max_retries,scheduled_ms)
        VALUES ($1,$2,$3,$4,$5,$6,$7,'queued',$8,$9,$10,$10,$11,$12,$13,$14,$9)
        ON CONFLICT (project_id,env_id,task_id) DO NOTHING RETURNING ${fields}`,
        [...keys,name,release,cipher,hash,String(interval_sec),due,String(now),revision(),cron,String(utc_offset),String(max_retries)],opts));
      if(result.rows.length)return result.rows[0];
      const existing=(await db.query('SELECT '+fields+',spec_hash FROM wcp_tasks WHERE '+key,keys,opts)).rows[0];
      if(existing?.spec_hash!==hash)throw new VxCloudError('TASK_KEY_CONFLICT',409);
      const {spec_hash,...task}=existing;
      return task;
    }
    const row=(await db.query('SELECT task_state,revision,due_ms,release_id FROM wcp_tasks WHERE '+key,keys,opts)).rows[0];
    if(!row)throw new VxCloudError('TASK_NOT_FOUND',404);
    const state=transitions[action][row.task_state];
    if(!state||row.revision!==body.revision)throw changed();
    if(state==='queued' && row.release_id!==env.active_release_id)throw new VxCloudError('RELEASE_CHANGED',409);
    const result=await retryDatabase(()=>db.query(`UPDATE wcp_tasks SET task_state=$4,revision=$5,updated_ms=$6,due_ms=$7${action==='retry'?',retry_count=0':''}
      WHERE ${key} AND revision=$8 RETURNING ${fields}`,
      [...keys,state,revision(),String(now),String(action==='retry'?now:row.due_ms),row.revision],opts));
    if(!result.rows.length)throw changed();
    return result.rows[0];
  });
}

// A lease expiry cannot tell us whether a business write committed. Never replay it automatically.
export async function runTaskTick(runtime,config,tenant) {
  const db=runtime.db,opts=options(config),now=Date.now(),stamp=String(now);
  await replayResults(db,opts,config);
  const expired=(await db.query(`SELECT project_id,env_id,task_id,revision,last_request FROM wcp_tasks
    WHERE task_state='running' AND lease_until<=$1 ORDER BY lease_until LIMIT 1`,[stamp],opts)).rows[0];
  const awaitingResult=expired && config.dataRoot && /^[a-f0-9]{32}$/.test(expired.revision)
    && fs.existsSync(path.join(config.dataRoot,'task-results',expired.revision+'.result'));
  if(expired && !awaitingResult){
    // Resolve the pending row before BEGIN so a growing audit table cannot
    // lengthen the write transaction. Recheck every boundary in the UPDATE.
    const binding=[expired.project_id,expired.env_id,expired.last_request];
    const pending=(await db.query(`SELECT event_id FROM wcp_operation_audit
      WHERE project_id=$1 AND env_id=$2 AND request_id=$3 AND action='task.run' AND outcome='pending' LIMIT 1`,
      binding,opts)).rows[0];
    try {
      await db.transaction(async tx=>{
        const changed=await tx.query(`UPDATE wcp_tasks SET task_state='unknown',last_error='LEASE_EXPIRED',revision=$4,updated_ms=$5
          WHERE ${key} AND revision=$6 AND task_state='running' RETURNING task_id`,
          [expired.project_id,expired.env_id,expired.task_id,revision(),stamp,expired.revision],opts);
        if(changed.rows.length && pending)await tx.execute(`UPDATE wcp_operation_audit SET outcome='failed',error_code='LEASE_EXPIRED'
          WHERE event_id=$4 AND project_id=$1 AND env_id=$2 AND request_id=$3 AND action='task.run' AND outcome='pending'`,
          [...binding,pending.event_id],opts);
      },opts);
    } catch(error){
      // Leave the expired lease for the next tick, without starving other owners.
      if(!serializationAbort(error))throw error;
      console.warn('[vxcloud] lease cleanup deferred: serialization conflict');
    }
  }
  const until=now+650;
  // Re-evaluate fair ordering after each claim. Never reserve a batch that
  // could outlive its worker. Share one tenant runtime for this bounded tick.
  for(let i=0;i<4;i++){
    if(i && Date.now()>=until)break;
    if(!await dispatchOne(runtime,config,tenant,Date.now()))break;
  }
}

async function dispatchOne(runtime,config,tenant,now){
  const db=runtime.db,opts=options(config),stamp=String(now);
  // One turn per owner across all projects and environments. Only due tasks
  // compete, so an idle tenant never blocks a busy queue.
  const job=(await db.query(`SELECT t.project_id,t.env_id,t.task_id,t.revision,p.owner_user_id,
      COALESCE(s.served_ms,0) AS served FROM wcp_tasks t
    JOIN wcp_projects p ON t.project_id=p.project_id
    LEFT JOIN wcp_task_turns s ON p.owner_user_id=s.owner_id
    WHERE t.task_state='queued' AND t.due_ms<=$1
    ORDER BY served,t.due_ms,t.task_id LIMIT 1`,[stamp],opts)).rows[0];
  if(!job)return;
  const keys=[job.project_id,job.env_id,job.task_id],lease=revision(),request='task_'+lease;
  const auditId='evt_'+randomHex(12);
  const row=await retryDatabase(()=>db.transaction(async tx=>{
    const claim=(await tx.query(`UPDATE wcp_tasks SET task_state='running',revision=$4,updated_ms=$5,lease_until=$6,
      last_request=$7,attempts=attempts+1,started_ms=$5,wait_ms=$5-due_ms,duration_ms=0
      WHERE ${key} AND revision=$8 AND task_state='queued'
      RETURNING function_name,release_id,payload_enc,due_ms,interval_sec,cron_expr,utc_offset,max_retries,retry_count,scheduled_ms`,
      [...keys,lease,stamp,String(now+300000),request,job.revision],opts)).rows[0];
    if(!claim)return;
    await tx.execute(`INSERT INTO wcp_task_turns (owner_id,served_ms) VALUES ($1,$2)
      ON CONFLICT (owner_id) DO UPDATE SET served_ms=$2`,[job.owner_user_id,stamp],opts);
    await tx.execute(`INSERT INTO wcp_operation_audit
      (event_id,env_id,project_id,actor_id,channel,action,target,request_id,outcome,created_ms)
      VALUES ($1,$2,$3,'system','scheduler','task.run',$4,$5,'pending',$6)`,
      [auditId,job.env_id,job.project_id,[job.task_id,claim.function_name].join(' · ').slice(0,256),request,stamp],opts);
    return claim;
  },opts));
  if(!row)return;
  let error='';
  try {
    const event=JSON.parse(decryptSecret(row.payload_enc,config.masterKey,aad(keys)));
    await tenant.runTask(runtime,request,job,row,event);
  } catch(e) {
    error=e instanceof VxCloudError && /^[A-Z0-9_]{1,64}$/.test(e.code)?e.code:'TASK_FAILED';
  }
  const end=Date.now();
  const {state,due,scheduled,retries}=outcome(row,error,end);
  const receipt={keys,lease,auditId,end,error,state,due,scheduled,retries,duration:Math.max(0,end-now)};
  // Persist only the result, never the event. A crash after the handler can
  // leave an outstanding receipt, which is safe to apply using the lease CAS.
  let file;
  if(config.dataRoot){
    try {file=saveResult(config,receipt);}
    catch {console.warn('[vxcloud] task result journal unavailable');}
  }
  await finalize(db,opts,receipt);
  if(file)forget(file);
  return true;
}

function saveResult(config,result){
  const dir=path.join(config.dataRoot,'task-results');
  fs.mkdirSync(dir,{recursive:true,mode:0o700});
  const name=result.lease+'.result',file=path.join(dir,name);
  const body=encryptSecret(JSON.stringify(result),config.masterKey,'task-result:'+name);
  fs.writeFileSync(file+'.tmp',body,{flag:'wx',mode:0o600});
  fs.renameSync(file+'.tmp',file);
  return file;
}
function forget(file){
  try{fs.rmSync(file,{force:true});}catch{console.warn('[vxcloud] task journal cleanup pending');}
}
function readResult(config,name){
  const file=path.join(config.dataRoot,'task-results',name);
  const result=JSON.parse(decryptSecret(fs.readFileSync(file,'utf8'),config.masterKey,'task-result:'+name));
  if(result.lease+'.result'!==name)throw changed();
  return {file,result};
}

let recoveryCursor=0;
async function replayResults(db,opts,config){
  if(!config.dataRoot)return;
  const dir=path.join(config.dataRoot,'task-results');
  if(!fs.existsSync(dir))return;
  const names=fs.readdirSync(dir).filter(n=>/^[a-f0-9]{32}\.result$/.test(n));
  // A damaged receipt must not permanently block the other tenants.
  if(!names.length)return;
  const first=recoveryCursor%names.length;
  recoveryCursor+=4;
  for(const name of names.slice(first).concat(names.slice(0,first)).slice(0,4)){
    try{
      const {file,result}=readResult(config,name);
      await finalize(db,opts,result);
      forget(file);
    }catch{console.warn('[vxcloud] task result deferred');}
  }
}

async function finalize(db,opts,receipt){
  const {keys,lease,auditId,end,error,state,due,scheduled,retries,duration}=receipt;
  const request='task_'+lease;
  // The handler is outside both retry boundaries. A stale lease cannot finalize.
  await retryDatabase(()=>db.transaction(async tx=>{
    const saved=await tx.query(`UPDATE wcp_tasks SET task_state=$4,revision=$5,updated_ms=$6,lease_until=0,last_error=$7,due_ms=$8,
    scheduled_ms=$10,retry_count=$11,duration_ms=$12
    WHERE ${key} AND revision=$9 AND task_state='running' AND last_request=$13 RETURNING task_id`,
    [...keys,state,revision(),String(end),error,String(due),lease,String(scheduled),String(retries),String(duration),request],opts);
    if(!saved.rows.length)return; // Already committed or fenced by a new lease.
    const audit=await tx.query(`UPDATE wcp_operation_audit SET outcome=$1,error_code=$2
      WHERE event_id=$3 AND project_id=$4 AND env_id=$5 AND request_id=$6 AND outcome='pending' RETURNING event_id`,
      [error?'failed':'ok',error,auditId,keys[0],keys[1],request],opts);
    if(!audit.rows.length)throw changed();
  },opts));
}

export function outcome(row,error,end){
  const due=Number(row.due_ms),scheduled=Number(row.scheduled_ms)||due,retries=Number(row.retry_count||0);
  if(error){
    // Explicit opt-in for idempotent handlers only. Do not repeat unknown commits.
    if(['FUNCTION_FAILED','WECHAT_UNAVAILABLE'].includes(error)&&retries<Number(row.max_retries)){
      return {state:'queued',scheduled,due:end+5000*2**retries,retries:retries+1};
    }
    const unknown=['FUNCTION_TIMEOUT','TRANSACTION_COMMIT_UNKNOWN','LEASE_EXPIRED'].includes(error);
    return {state:unknown?'unknown':'failed',due,scheduled,retries};
  }
  const next=row.cron_expr?nextCron(row.cron_expr,Number(row.utc_offset),end):nextDue(scheduled,Number(row.interval_sec),end);
  return next?{state:'queued',scheduled:next,due:next,retries:0}:{state:'done',due,scheduled,retries};
}
