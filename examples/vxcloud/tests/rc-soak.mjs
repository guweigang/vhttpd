import fs from 'node:fs';
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {setTimeout as sleep} from 'node:timers/promises';
import {connect} from '../cli/relay.mjs';
import {directHandler} from '../cli/local.mjs';
import {inspect} from '../cli/project.mjs';

const {SOAK_DIR:dir,HOME_PROJECTS:projects,VXCLOUD_BASE_URL:base,VXCLOUD_RELAY_URL:relay}=process.env;
assert(/^http:\/\/127\.0\.0\.1:\d+$/.test(base)&&/^ws:\/\/127\.0\.0\.1:\d+\/relay$/.test(relay));
assert(/^\/tmp\/vxrc\.[a-zA-Z0-9]+$/.test(dir));
const duration=Number(process.env.SOAK_SECONDS)*1000;
assert(duration>=30000 && duration<=3600000);
const log=(name,op,data={})=>fs.appendFileSync(dir+'/samples.jsonl',JSON.stringify({at:Date.now(),name,op,...data})+'\n');
const sha=x=>createHash('sha256').update(x).digest('hex');
async function post(url,body,token,step,expected=200){
  const r=await fetch(base+url,{method:'POST',redirect:'error',signal:AbortSignal.timeout(32000),
    headers:{'content-type':'application/json',...(url==='/api/console/vman'?{origin:'https://cloud.vman.pub'}:{}),
      ...(token?{authorization:'Bearer '+token}:{}),...(step?{'x-vman-code':step,'x-vman-verifier':'e'.repeat(64)}:{})},body:JSON.stringify(body)});
  const text=await r.text();
  let j;
  try{j=JSON.parse(text)}catch{throw Error('HTTP '+r.status+' non-JSON')}
  if(r.status!==expected)throw Error(url.split('/').at(-1)+' '+r.status+' '+(j.error?.code||'unexpected'));
  return j;
}
const root=dir+'/local';
fs.mkdirSync(root+'/cloudfunctions/transfer',{recursive:true});
fs.writeFileSync(root+'/cloudfunctions/transfer/index.js',`
const c=require('wx-server-sdk');c.init();
exports.main=async e=>{
  if(!e.fileID)return c.uploadFile({cloudPath:'same.bin',fileContent:Buffer.alloc(10485760,e.byte)});
  const {fileContent:b}=await c.downloadFile({fileID:e.fileID});
  const good=b.length===10485760 && !b.some(v=>v!==e.byte);
  await c.deleteFile({fileList:[e.fileID]});
  return {good};
};`);
const tenants=[];
async function setup(name,i){
  const code=(i?'b':'a').repeat(64);
  const {token}=await post('/api/console/vman',{mode:'activate',accepted:true,inviteCode:'SOAK-RC',code,verifier:'e'.repeat(64)});
  const owner=(p,b,status)=>post('/api/console/'+p,b,token,code,status);
  const {project}=await owner('projects',{name:name+'-soak'},201);
  const {environment}=await owner('envs',{projectId:project.projectId,name:'dev',wxAppId:'wx_'+name,wxAppSecret:'fixture-only'},201);
  const env_id=environment.envId;
  const pat=(await owner('tokens',{name:'soak',scopes:'envs,deploy,logs,takeover,tasks'},201)).token;
  const inspected=inspect(projects+'/miniprogram-'+name,i?'server/vhttpd/app':'server/apps/bodytest');
  assert.equal(inspected.report.blockers,0);
  const files=inspected.files.filter(f=>!f.path.startsWith('cloudfunctions/virtualPay'));
  const conn=await connect(relay,pat);
  const rpc=(route,b)=>conn.rpc('workbench/remote/'+route,{env_id,...b});
  const {deployment_id}=await rpc('deploy.prepare',{files});
  const release=await rpc('deploy.commit',{deployment_id,note:'RC soak fixture'});
  assert.equal(release.status,'completed');
  const res=(op,b={},status)=>owner('resources/'+op,{env_id,...b},status);
  const task=b=>rpc('tasks',b);
  const login=async code=>(await post('/v1/'+env_id+'/auth/login',{code})).token;
  const phone=await login('reader'),device=await login('transfer');
  const call=async(fn,event,t=phone)=>(await post('/v1/'+env_id+'/functions/'+fn,event,t)).result;
  const probe=i?'hello':'getOpenId';
  const business=async()=>{
    if(i){
      const r=await call('user',{$url:'getConfigs',data:{names:['soak']}});
      assert(r.success && r.configs.soak.title===name);
    }else{
      const r=await call('familyRecords',{action:'getAccess'});
      assert(r.ok && r.premium===false);
    }
  };
  if(i)await res('create',{collection:'app_configs',id:'soak',document:{name:'soak',type:'2',title:name,version:'test',content:'fixture'}});
  await business();
  const identify=async()=>{
    const r=await call(probe,{});
    if(i)assert.equal(r.environment,env_id);
    else assert.equal(r.openid,'e2e_openid_wx_bodytest_reader');
  };
  await identify();
  const cron=await task({action:'schedule',name:probe,cron:'* * * * *'});
  const sentinel={collection:'soak',id:'sentinel'};
  await res('create',{...sentinel,document:{name}});
  log(name,'ready',{files:files.length,digest:sha(JSON.stringify(files)),env_id,project:project.projectId});
  return {name,i,env_id,conn,res,call,pat,device,phone,probe,task,cron,identify,business,sentinel};
}
const sample=async(t,op,fn)=>{
  const start=Date.now();
  try{const data=await fn();log(t.name,op,{ms:Date.now()-start,...data});}
  catch(e){log(t.name,op,{ms:Date.now()-start,error:String(e.message).slice(0,90)});}
};
async function isolate(t,b){
  await post('/v1/'+b.env_id+'/functions/'+b.probe,{},t.phone,null,401);
  await t.res('health',{env_id:b.env_id},404);
  await assert.rejects(t.task({action:'list',env_id:b.env_id}),/404/);
  assert.equal(JSON.parse((await t.res('read',t.sentinel)).text).name,t.name);
}
async function capacity(t,index){
  const key={collection:'pressure',id:'slot'+index};
  const doc={...key,document:{pad:'x'.repeat(36000)}};
  const ids=[key.id,key.id+'b'];
  const results=await Promise.allSettled(ids.map(id=>t.res('create',{...doc,id})));
  const winners=ids.filter((_,i)=>results[i].status==='fulfilled');
  log(t.name,'contenders',{outcomes:results.map(r=>r.status==='fulfilled'?'accepted':r.reason.message.slice(0,75))});
  try{
    assert.equal(winners.length,1);
    assert.equal(results.find(r=>r.status==='rejected').reason.message,'create 429 DATABASE_CAPACITY_EXCEEDED');
    const budget=(await t.res('health')).budget;
    assert(budget.database_bytes>=36000 && budget.database_bytes<=65536);
    const err=await t.res('create',{...doc,id:key.id+'c'},429);
    assert.equal(err.error.code,'DATABASE_CAPACITY_EXCEEDED');
    return {used:budget.database_bytes,loser:results.find(r=>r.status==='rejected').reason.message};
  }finally{
    for(const id of winners)await t.res('remove',{...key,id,revision:(await t.res('read',{...key,id})).revision});
  }
}
async function transfer(t,b,k){
  const account='e2e_openid_wx_'+t.name+'_transfer';
  let link;
  const counts={part:0,read:0};
  const handle=directHandler(t.env_id,account,root,async body=>{
    const {action}=body.operation;
    if(action in counts)counts[action]++;
    return link.rpc('workbench/remote/debug.resource',body);
  });
  link=await connect(relay,t.pat,handle);
  try{
    await link.rpc('debug/control',{action:'start',app_id:t.env_id,accounts:[account],ttl_ms:60000});
    const byte=1+(2*k+t.i)%253;
    const {fileID}=await t.call('transfer',{byte},t.device);
    assert(fileID);
    log(t.name,'uploaded',{parts:counts.part});
    const budget=(await t.res('health')).budget;
    assert.equal(budget.storage_bytes,10485760);
    const denied=await t.res('upload',{path:'overflow.bin',base64:'YQ=='},429);
    assert.equal(denied.error.code,'STORAGE_CAPACITY_EXCEEDED');
    await b.res('download',{fileID,revision:'foreign'},404);
    log(t.name,'storageDenied');
    const {good}=await t.call('transfer',{fileID,byte},t.device);
    assert(good);
    assert.equal((await t.res('health')).budget.storage_bytes,0);
    return counts;
  }finally{link.close();await link.closed}
}
async function burst(t,k){
  const ids=[];
  for(let j=0;j<3;j++){
    const input={action:'create',name:t.probe,idempotency_key:'slot_'+k+'_'+j};
    const {task_id}=await t.task(input);
    if(!j)assert.equal((await t.task(input)).task_id,task_id);
    ids.push(task_id);
  }
  const stop=Date.now()+45000;
  while(ids.length&&Date.now()<stop){
    await sleep(1800);
    const {items}=await t.task({action:'list'});
    for(const r of items.filter(r=>ids.includes(r.task_id)&&r.task_state!=='queued'&&r.task_state!=='running')){
      log(t.name,'job',{state:r.task_state,wait:+r.wait_ms,run:+r.duration_ms,attempts:+r.attempts});
      ids.splice(ids.indexOf(r.task_id),1);
    }
  }
  assert.equal(ids.length,0);
}
async function main(){
  const service=await (await fetch(base+'/healthz')).json();
  assert.equal(service.version,'0.8.0-rc.2');
  await post('/api/admin/invites',{code:'SOAK-RC',maxUses:2},process.env.VXCLOUD_ADMIN_TOKEN,null,201);
  for(const n of ['bodytest','meetup'])tenants.push(await setup(n,tenants.length));
  for(const t of tenants)await isolate(t,tenants[1-t.i]);
  const start=Date.now(),end=start+duration;
  log('both','start',{duration,lanes:+process.env.SOAK_LANES,pid:Number(process.env.SOAK_PID)});
  const loops=[];
  for(const t of tenants){
    const b=tenants[1-t.i];
    function loop(op,interval,fn,offset=0){
      loops.push((async()=>{
        await sleep(offset);
        for(let k=0;Date.now()<end;k++){
          const next=Date.now()+interval;
          await sample(t,op,()=>fn(k));
          await sleep(Math.max(0,Math.min(next,end)-Date.now()));
        }
      })());
    }
    loop('business',550,t.business);
    loop('identity',560,t.identify,250);
    loop('isolation',15000,()=>isolate(t,b),1000);
    loop('capacity',20000,k=>capacity(t,k),3000);
    loop('burst',16000,k=>burst(t,k),600);
    loop('file',30000,k=>transfer(t,b,k),6500);
    loop('cron',9000,async()=>{
      const r=(await t.task({action:'list',task_id:t.cron.task_id})).items[0];
      return {state:r.task_state,attempts:+r.attempts,wait:+r.wait_ms,run:+r.duration_ms};
    });
  }
  await Promise.all(loops);
  await sleep(6500);
  for(const t of tenants){
    const r=(await t.task({action:'list',task_id:t.cron.task_id})).items[0];
    log(t.name,'final',{attempts:+r.attempts,state:r.task_state,budget:(await t.res('health')).budget});
    await isolate(t,tenants[1-t.i]);
    t.conn.close();
  }
  log('both','end',{elapsed:Date.now()-start});
  await sleep(12000); // allow the independent SQL observer to sample the drained queue
}
main().catch(e=>{console.error('SOAK FAILED',e.stack?.slice(0,480));process.exit(1)});
