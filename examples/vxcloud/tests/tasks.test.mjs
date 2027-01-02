import assert from 'node:assert/strict';
import {readPlatformConfig,VxCloudError} from '../lib/config.mjs';
import {encryptSecret} from '../lib/crypto.mjs';
import {runTaskTick,nextDue} from '../lib/tasks.mjs';
import {createTenantRuntime} from '../lib/tenant-runtime.mjs';

const config={...readPlatformConfig({VXCLOUD_MASTER_KEY:'local tasks fixture secret only'}),dataRoot:null};
assert.equal(nextDue(1000,0,2000),0);
assert.equal(nextDue(1000,60,61000),121000);
assert.equal(nextDue(1000,60,60001001),60061000);
const job={project_id:'p',env_id:'env_dev',task_id:'t',revision:'revision'};
const keys=['p','env_dev','t'];
const row={release_id:'rel_1',function_name:'test',due_ms:10,interval_sec:0,
  payload_enc:encryptSecret('{"value":"sensitive-event"}',config.masterKey,'task:'+keys.join(':'))};
let lease,finished,expired,invocations=0;
const audit=[];
const db={
  transaction:work=>work(db),
  async query(sql,args){
    if(sql.startsWith('SELECT event_id'))return {rows:[{event_id:'evt_fixture'}]};
    if(sql.includes('lease_until<='))return {rows:expired?[job]:[]};
    if(sql.startsWith('SELECT t.project_id'))return {rows:expired||lease?[]:[job]};
    if(sql.startsWith('UPDATE wcp_operation_audit')){
      audit.push(args);
      return {rows:[{event_id:args[2]}]};
    }
    if(sql.includes("AND task_state='running'")){
      await db.execute(sql,args);
      return {rows:[job]};
    }
    assert.match(sql,/AND revision=\$8 AND task_state='queued'/);
    assert.deepEqual(args.slice(0,3),keys);
    if(lease)return {rows:[]};
    lease=args[3];
    return {rows:[row]};
  },
  async execute(sql,args){
    if(sql.includes('wcp_task_turns'))return;
    if(sql.includes('wcp_operation_audit')){audit.push(args);return}
    assert.deepEqual(args.slice(0,3),keys);
    assert.match(sql,/AND revision=\$\d AND task_state='running'/);
    assert.equal(expired?args.at(-1):args[8],expired?job.revision:lease);
    finished=expired?'unknown':args[3];
  }
};
const tick=runTask=>runTaskTick({db},config,{runTask});
const success=async(runtime,request,j,r,event)=>{
  assert.equal(request,'task_'+lease);
  assert.equal(event.value,'sensitive-event');
  invocations++;
};
await Promise.all([tick(success),tick(success)]);
assert.equal(invocations,1);
assert.equal(finished,'done');
assert(!JSON.stringify(audit).includes('sensitive-event'));
lease=null;
await tick(async()=>{throw new VxCloudError('FUNCTION_TIMEOUT',504)});
assert.equal(finished,'unknown');
lease=null;
row.payload_enc=encryptSecret('{}',config.masterKey,'task:p:env_other:t');
await tick(success);
assert.equal(finished,'failed');
expired=true;
await tick(success);
assert.equal(finished,'unknown');
assert.equal(invocations,1);

// Simulate a serialization abort at final COMMIT. Replay SQL only.
expired=false;
lease=null;
row.payload_enc=encryptSecret('{"value":"sensitive-event"}',config.masterKey,'task:'+keys.join(':'));
const normal=db.transaction;
let commits=0;
db.transaction=async work=>{
  const result=await work(db);
  if(++commits===2)throw Object.assign(Error('conflict'),{code:'40001'});
  return result;
};
await tick(success);
assert.equal(commits,3);
assert.equal(invocations,2);
assert.equal(audit.at(-1)[0],'ok');
assert.equal(audit.at(-1)[5],'task_'+lease);
lease=null;
commits=0;
db.transaction=async work=>{
  const result=await work(db);
  if(++commits===2)throw Error('commit response lost');
  return result;
};
await assert.rejects(tick(success),/commit response lost/);
assert.equal(commits,2);
assert.equal(invocations,3);
db.transaction=normal;

const tenant=createTenantRuntime(config);
const runtime={db:{query:async sql=>({rows:sql.includes('FROM wcp_envs')?[{
  env_id:job.env_id,project_id:job.project_id,status:'active',active_release_id:'rel_new'
}]:[]})}};
await assert.rejects(tenant.runTask(runtime,'request',job,row,{}),{code:'RELEASE_CHANGED'});
await assert.rejects(tenant.runTask(runtime,'request',{...job,project_id:'other'},row,{}),{code:'ENV_NOT_FOUND'});
console.log('PASS concurrent lease, no catch-up storm, timeout/expiry, encrypted tenant binding and release guard');

// Verify that the actual modal binds actions to its environment and reuses the key
// after a lost response, without relying on a browser or a live console session.
const {readFileSync}=await import('node:fs');
const {runInNewContext}=await import('node:vm');
const {webcrypto}=await import('node:crypto');
const elements={},creates=[];
const $=id=>elements[id]??={isConnected:true,querySelectorAll:()=>[]};
const form=$('taskForm');
form.elements={cron:{value:''},retries:{value:'0'},fn:{value:'report'},delay:{value:'10'},interval:{value:'60'},payload:{value:'{"id":42}'}};
form.reset=()=>{};
form.parentElement={open:true};
const ui={$,state:{environments:[{env_id:'dev'}]},crypto:webcrypto,openModal(){},
  async api(route,method,body){
    assert.equal(route,'/api/console/tasks');
    assert.equal(body.env_id,'dev');
    if(body.action==='create'){
      creates.push(body);
      if(creates.length===1)throw Error('lost response');
    }
    return {items:[],next:''};
  }};
runInNewContext(readFileSync(new URL('../console/tasks.js',import.meta.url),'utf8')+
  "\nopenTasks('dev');",ui);
const settle=()=>new Promise(resolve=>setImmediate(resolve));
await settle();
for(let i=0;i<2;i++){
  form.onsubmit({preventDefault(){}});
  await settle();
}
assert.equal(creates.length,2);
assert.equal(creates[0].idempotency_key,creates[1].idempotency_key);
assert.equal(creates[0].interval_sec,60);
assert.equal(creates[0].event.id,42);
assert.equal(form.parentElement.open,false);
console.log('PASS console task form environment, timing and resubmission');

import {nextCron} from '../lib/cron.mjs';
import {outcome} from '../lib/tasks.mjs';
const iso=(expr,ts,offset=0)=>new Date(nextCron(expr,offset,Date.parse(ts))).toISOString();
assert.equal(iso('0 9 * * 1-5','2027-01-01T01:00:00Z',480),'2027-01-04T01:00:00.000Z');
assert.equal(iso('*/15 8-10/2 * * 0,6','2027-01-02T08:59:59Z'),'2027-01-02T10:00:00.000Z');
assert.equal(iso('0 0 29 2 *','2096-03-01T00:00:00Z'),'2104-02-29T00:00:00.000Z');
assert.equal(iso('0 0 1 * 7','2027-01-02T00:00:00Z',-300),'2027-01-03T05:00:00.000Z');
for(const bad of ['* * *','* * * * * *','60 0 * * *','*/0 * * * *','0 0 31 2 *','0 0 * * 8','* 9-8 * * *'])
  assert.throws(()=>nextCron(bad,0,Date.now()),{code:'INVALID_CRON'});
const timed={due_ms:500,scheduled_ms:500,interval_sec:60,max_retries:2,retry_count:0};
const backoff=outcome(timed,'FUNCTION_FAILED',600);
assert.deepEqual(backoff,{state:'queued',scheduled:500,due:5600,retries:1});
assert.equal(outcome({...timed,retry_count:1},'FUNCTION_FAILED',6000).due,16000);
assert.equal(outcome({...timed,retry_count:2},'FUNCTION_FAILED',6000).state,'failed');
assert.equal(outcome({...timed,due_ms:5600,retry_count:1},'',69000).due,120500);
for(const code of ['COLLECTION_FORBIDDEN','RELEASE_CHANGED','ENV_NOT_FOUND'])assert.equal(outcome(timed,code,500).state,'failed');
for(const code of ['FUNCTION_TIMEOUT','TRANSACTION_COMMIT_UNKNOWN'])assert.equal(outcome(timed,code,500).state,'unknown');
console.log('PASS numeric Cron, leap day, timezone, bounded retries and interval alignment');

// A legacy server must reject a schedule instead of treating it as immediate.
let advanced;
ui.api=async(route,method,body)=>{
  if(body.action!=='list') advanced=body;
  return {items:[],next:''};
};
form.elements.cron.value='0 9 * * 1-5';
form.elements.offset={value:'480'};
form.elements.delay.value='0';
form.elements.interval.value='0';
form.oninput();
form.onsubmit({preventDefault(){}});
await settle();
assert.equal(advanced.action,'schedule');
assert.equal(advanced.utc_offset,480);
assert.equal(advanced.cron,'0 9 * * 1-5');

// A busy lease sweeper must still give other owners their turn.
expired=true;
let scanned=false;
const busyDB={
  async query(sql,args){
    if(sql.startsWith('SELECT t.project_id'))scanned=true;
    return db.query(sql,args);
  },
  async transaction(){throw Object.assign(Error('serialization conflict'),{code:'40001'});}
};
await runTaskTick({db:busyDB},config,{runTask:success});
assert(scanned);
assert.equal(invocations,3);

// A tick reselects each turn, without claiming the rest of a busy queue.
expired=false;
lease=null;
let claims=0;
const batchDB={
  ...db,
  transaction:work=>work(batchDB),
  async query(sql,args){
    if(sql.startsWith('SELECT t.project_id')){
      lease=null;
      return {rows:[{...job,owner_user_id:'owner'+claims%2}]};
    }
    return db.query(sql,args);
  }
};
await runTaskTick({db:batchDB},config,{async runTask(rt,id,turn){
  assert.equal(turn.owner_user_id,'owner'+claims%2);
  claims++;
}});
assert.equal(claims,4);

// A failed final COMMIT leaves an encrypted, lease-fenced result, never a job replay.
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
const dataRoot=fs.mkdtempSync(path.join(os.tmpdir(),'task-replay-'));
try{
  let executions=0;
  lease=null;
  commits=0;
  const recover=()=>runTaskTick({db},{...config,dataRoot},{async runTask(){executions++;}});
  db.transaction=async work=>{
    const value=await work(db);
    if(++commits===2)throw Error('lost acknowledgement');
    return value;
  };
  await assert.rejects(recover(),/lost acknowledgement/);
  const dir=path.join(dataRoot,'task-results');
  assert.deepEqual(fs.readdirSync(dir),[lease+'.result']);
  const before=audit.length;
  await recover();
  assert.equal(executions,1);
  assert.equal(audit.length,before+1);
  assert.equal(audit.at(-1)[5],'task_'+lease);
  assert.deepEqual(fs.readdirSync(dir),[]);
}finally{db.transaction=normal;fs.rmSync(dataRoot,{recursive:true,force:true});}
