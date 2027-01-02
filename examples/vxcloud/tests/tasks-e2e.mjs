import assert from 'node:assert/strict';
import {setTimeout as delay} from 'node:timers/promises';

export async function taskTest({httpJson,alice,bob,aliceEnvId,bobEnvId,devId,aliceConn,bobConn,resource}) {
  const route='workbench/remote/tasks',env_id=aliceEnvId;
  const rpc=(action,fields={})=>aliceConn.ws.rpc(route,{env_id,action,...fields});
  const web=(action,fields={},step='a',token=alice.body.token)=>httpJson('/api/console/tasks',
    {method:'POST',token,step,body:{env_id,action,...fields}});
  const ok=async response=>{
    const {status,body}=await response;
    assert.equal(status,200,JSON.stringify(body).slice(0,200));
    return body;
  };
  const get=async task_id=>(await ok(web('list',{task_id}))).items[0];
  async function wait(task_id,state){
    const until=Date.now()+30000;
    let row;
    do{
      await delay(450);
      row=await get(task_id);
      if(row.task_state===state&&Number(row.attempts)>0)return row;
      if(['done','failed','unknown'].includes(row.task_state))break;
    }while(Date.now()<until);
    assert.fail(JSON.stringify(row));
  }
  assert.equal((await bobConn.ws.rpc(route,{env_id,action:'list'})).status,403);
  assert.equal((await web('list',{},'',bob.body.token)).status,404);
  assert.equal((await web('create',{name:'todo'},'')).status,403);
  assert.equal((await rpc('create',{name:'todo',interval_sec:1})).status,400);
  assert.equal((await rpc('create',{name:'absent'})).status,404);
  const input={name:'todo',idempotency_key:'test-once',event:{title:'private-task-input',OPENID:'spoof'}};
  const once=await ok(rpc('create',input));
  assert.equal((await ok(web('create',input))).task_id,once.task_id);
  assert.equal((await rpc('create',{...input,event:{}})).status,409);
  assert.equal((await ok(web('list',{env_id:devId,task_id:once.task_id}))).items.length,0);
  const done=await wait(once.task_id,'done');
  assert.equal(Number(done.attempts),1);
  assert(!JSON.stringify(done).includes('private-task-input'));
  const docs=(await resource('export',{collection:'todos'})).items.map(x=>JSON.parse(x.text));
  assert.equal(docs.filter(x=>x.title==='private-task-input'&&x.owner==='task:'+env_id).length,1);
  const identity=row=>({task_id:row.task_id,revision:row.revision});
  const {fileURLToPath}=await import('node:url');
  const {execFile}=await import('node:child_process');
  const {promisify}=await import('node:util');
  const credential=await ok(httpJson('/api/console/tokens',{method:'POST',token:alice.body.token,step:'a',
    body:{name:'queue-only',scopes:'tasks'}}).then(r=>({...r,status:r.status===201?200:r.status})));
  const cli=async(...args)=>JSON.parse((await promisify(execFile)(process.execPath,
    [fileURLToPath(new URL('../cli/vxcloud.mjs',import.meta.url)),'tasks','--env',env_id,...args],
    {env:{VXCLOUD_TOKEN:credential.token,VXCLOUD_RELAY_URL:process.env.VXCLOUD_RELAY_URL},timeout:25000})).stdout);
  const delayed=await cli('--action','create','--function','todo','--delay','3600','--key','cli-test','--apply');
  assert.equal((await cli('--id',delayed.task_id)).items[0].task_state,'queued');
  assert.equal((await cli('--action','cancel','--id',delayed.task_id,'--revision',delayed.revision,'--apply')).task_state,'cancelled');
  console.log('PASS dedicated tasks CLI token, deferred execution and cancellation');
  assert.equal((await rpc('create',{name:'todo',cron:'0 0 31 2 *'})).status,400);
  assert.equal((await rpc('create',{name:'todo',cron:'* * * * *',interval_sec:60})).status,400);
  const cron=await cli('--action','create','--function','todo','--cron','* * * * *','--utc-offset','480','--apply');
  assert.equal(Number(cron.due_ms)%60000,0);
  assert.equal(Number(cron.utc_offset),480);
  const timer=await ok(web('create',{name:'todo',event:{$url:'clock'},interval_sec:60,delay_sec:5}));
  const paused=await ok(rpc('pause',identity(timer)));
  assert.equal((await web('cancel',identity(timer))).status,409);
  assert.equal((await rpc('resume',{...identity(paused),env_id:devId})).status,404);
  await ok(web('resume',identity(paused)));
  const next=await wait(timer.task_id,'queued');
  assert(Number(next.due_ms)>Number(timer.due_ms));
  assert.equal((await ok(rpc('cancel',identity(next)))).task_state,'cancelled');
  const rule=await resource('access',{collection:'todos'});
  const locked=await resource('access-set',{collection:'todos',mode:'deny',revision:rule.revision});
  const blocked=await ok(web('create',{name:'todo',max_retries:2}));
  const failure=await wait(blocked.task_id,'failed');
  assert.equal(failure.last_error,'COLLECTION_FORBIDDEN');
  await resource('access-set',{collection:'todos',mode:'write',revision:locked.revision});
  await ok(rpc('retry',identity(failure)));
  assert.equal(Number((await wait(blocked.task_id,'done')).attempts),2);
  const audit=(await resource('audit',{channel:'scheduler'})).items;
  assert(audit.some(x=>x.action==='task.run'&&x.request_id===done.last_request));
  assert(!JSON.stringify(audit).includes('private-task-input'));
  console.log('PASS asynchronous task, interval, claim, idempotency, isolation, permissions, retry and audit');

  const retry=await ok(web('create',{name:'todo',event:{$url:'transient'},max_retries:1}));
  const recovered=await wait(retry.task_id,'done');
  assert.equal(Number(recovered.attempts),2);
  assert.equal(Number(recovered.retry_count),1);
  assert.equal(Number(recovered.scheduled_ms),Number(retry.due_ms));
  assert(Number(recovered.started_ms)>=Number(retry.due_ms)+5000);
  const busy=[];
  for(let i=0;i<5;i++)busy.push(await ok(rpc('create',{name:'todo',event:{$url:'clock'},delay_sec:2})));
  const newcomer=await ok(web('create',{env_id:bobEnvId,name:'todo',event:{$url:'clock'},delay_sec:2},'b',bob.body.token));
  const tail=await wait(busy.at(-1).task_id,'done');
  const second=(await ok(web('list',{env_id:bobEnvId,task_id:newcomer.task_id},'',bob.body.token))).items[0];
  assert.equal(second.task_state,'done');
  assert(Number(second.started_ms)<Number(tail.started_ms));
  assert(Number(done.wait_ms)<10000,'isolated invocation waited '+done.wait_ms+' ms');
  console.log('PASS retry and fair turns, wait ms single/busy-tail/newcomer',done.wait_ms,tail.wait_ms,second.wait_ms,'single duration ms',done.duration_ms);
  // Poll for the next wall-clock boundary separately from dispatch delay.
  await delay(Math.max(0,Number(cron.due_ms)-Date.now()));
  const fired=await wait(cron.task_id,'queued');
  assert(Number(fired.due_ms)>Number(cron.due_ms));
  await ok(rpc('cancel',identity(fired)));
  console.log('PASS five-field Cron real dispatch and rescheduling, wait ms',fired.wait_ms);
}
