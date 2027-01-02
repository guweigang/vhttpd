import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {pathToFileURL} from 'node:url';
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {inspect} from '../cli/project.mjs';
import {connect} from '../cli/relay.mjs';

const command=process.argv[1]&&pathToFileURL(process.argv[1]).href===import.meta.url?process.argv[2]:null;
process.umask(0o077);
const native=command==='native-init';
const clientTest=command==='client-init';
if(clientTest)assert(/^\/tmp\/vxdev\.[a-zA-Z0-9]+\/clients$/.test(process.argv[3]));
const state=clientTest?pathToFileURL(process.argv[3]+'/'):new URL(native?'../.runtime/native-dev/':'../.runtime/projects-dev/',import.meta.url);
const read=file=>fs.readFileSync(new URL(file,state),'utf8').trim();
const key=read('broker');
const base=clientTest?'http://127.0.0.1:21541':'http://127.0.0.1:21341';
const relayURL=clientTest?'ws://127.0.0.1:21542/relay':'ws://127.0.0.1:21342/relay';
const verifier='e'.repeat(64);
const db=fs.existsSync(new URL('dev.json',state))?JSON.parse(read('dev.json')):{};
function save(){
  fs.writeFileSync(new URL('next.json',state),JSON.stringify(db,null,2));
  fs.renameSync(new URL('next.json',state),new URL('dev.json',state));
}
async function api(route,body,token,code,status=200){
  const response=await fetch(base+route,{method:'POST',redirect:'error',headers:{
    'content-type':'application/json',origin:'https://cloud.vman.pub',
    ...(token?{authorization:'Bearer '+token}:{}),
    ...(code?{'x-vman-code':code,'x-vman-verifier':verifier}:{})
  },body:JSON.stringify(body)});
  const json=await response.json();
  if(response.status!==status)throw Error(route+' HTTP '+response.status+' '+(json.error?.code||'NOT_EXPECTED'));
  return json;
}
const digest=x=>createHash('sha256').update(JSON.stringify(x,(_,v)=>v&&typeof v==='object'&&!Array.isArray(v)?
  Object.fromEntries(Object.keys(v).sort().map(k=>[k,v[k]])):v)).digest('hex');
const names=['bodytest','meetup'];
const entries={};
for(const [i,name] of names.entries()){
  const code='ab'[i]+key.slice(1);
  const d=db[name]??={};
  if (d.token && (!d.sessionAt || Date.now()-d.sessionAt>86400000)) {
    d.token=(await api('/api/console/vman',{mode:'login',code,verifier})).token;
    d.sessionAt=Date.now();
    save();
  }
  const project=path.join(os.homedir(),'WeChatProjects','miniprogram-'+name);
  const {files,report}=inspect(project,name==='bodytest'?'server/apps/bodytest':'server/vhttpd/app');
  assert.equal(report.blockers,0);
  // Payment webhooks are private HTTP endpoints and must not become client-callable.
  const bundle=files.filter(x=>!x.path.startsWith('cloudfunctions/virtualPayNotify/'));
  const owner=(route,data,status=200)=>api('/api/console/'+route,data,d.token,code,status);
  const res=(op,args={},status)=>owner('resources/'+op,{env_id:d.env,...args},status);
  async function deploy(files){
    const relay=await connect(relayURL,d.pat);
    try{
      const rpc=(op,data)=>relay.rpc('workbench/remote/deploy.'+op,{env_id:d.env,...data});
      const preview=await rpc('prepare',{files});
      const next=await rpc('commit',{deployment_id:preview.deployment_id,note:'loopback development'});
      assert.equal(next.status,'completed');
      assert.ok(next.release_id);
      return next.release_id;
    }finally{relay.close();}
  }
  const login=async role=>(await api('/v1/'+d.env+'/auth/login',{code:key+'.'+role})).token;
  const call=async(token,fn,data,status)=>(await api('/v1/'+d.env+'/functions/'+fn,data,token,null,status)).result;
  async function exported(collection){
    const rows={};let after='';
    do{
      const page=await res('export',{collection,after});
      for(const item of page.items) rows[item.doc_id]=JSON.parse(item.text);
      after=page.next;
    }while(after);
    return rows;
  }
  entries[name]={d,name,owner,res,deploy,bundle,call,login,exported,code};
  if(command!=='init'&&!native&&!clientTest) continue;
  if(!d.token){
    const inviteCode='DEV-'+name.toUpperCase();
    if(!d.invited){
      await api('/api/admin/invites',{code:inviteCode,maxUses:1},read('admin'),null,201);
      d.invited=true;save();
    }
    d.token=(await api('/api/console/vman',{mode:'activate',code,verifier,accepted:true,inviteCode})).token;
    d.sessionAt=Date.now();
    save();
  }
  if(!d.project){d.project=(await owner('projects',{name:name+'-development'},201)).project.projectId;save();}
  const appid=native?JSON.parse(fs.readFileSync(path.join(project,'project.config.json'))).appid:name;
  if(!d.env){
    d.env=(await owner('envs',{name:'dev',projectId:d.project,wxAppId:appid,wxAppSecret:'fixture-only'},201)).environment.envId;
    save();
  }
  if(!d.pat){d.pat=(await owner('tokens',{name:'local-dev'},201)).token;save();}
  if(!native&&i===0) await owner('vars/upsert',{env_id:d.env,set:[{key:'FAMILY_SANDBOX_TESTER_OPENIDS',value:'local_bodytest_host',is_secret:false}]});
  if(d.source!==digest(bundle)){
    d.release=await deploy(bundle);
    d.source=digest(bundle);d.files=bundle.length;save();
  }
  console.log('DEPLOYED',name,d.project,d.env,d.release,d.files);
  if(clientTest)continue;
  if(native){
    const conn=await connect(relayURL,d.pat);
    try{
      const {environments}=await conn.rpc('workbench/remote/envs.list',{env_id:d.env});
      assert.equal(environments.length,1);
      const e=environments[0];
      assert(e.env_name==='dev'&&e.wx_app_id===appid&&e.project_id===d.project&&e.env_id===d.env&&e.active_release_id===d.release);
    }finally{conn.close()}
    if(name==='meetup'){
      // Agreements are mandatory project configuration. Never seed identities or consent records.
      const titles={privacy_policy:'隐私政策',user_agreement:'用户协议'};
      const names=Object.keys(titles);
      const collection='app_configs';
      const docs=Object.values(await exported(collection));
      const rows=[];
      for(const n of names){
        const content=fs.readFileSync(path.join(project,'docs',n+'.html'),'utf8');
        const existing=docs.filter(doc=>doc.name===n||doc._id===n);
        assert(content.trim()&&existing.length<=1,'Missing or conflicting agreement '+n);
        if(existing.length){
          const [doc]=existing;
          assert(doc.name===n&&doc.type==='2'&&doc.version&&doc.content===content,
            'Review agreement content and version before changing '+n);
        }else{
          // Same version as the application's server/vhttpd/bootstrap-local.py.
          rows.push({_id:n,name:n,type:'2',version:'20260120',title:titles[n],content});
        }
      }
      if(rows.length)assert.equal((await res('import',{collection,rows})).imported,rows.length);
      const {result}=await owner('functions/invoke',{env_id:d.env,release_id:d.release,name:'user',event:{$url:'getConfigs',data:{names}}});
      assert(result.success);
      for(const n of names){
        const doc=result.configs[n];
        assert(doc?.version&&doc.title&&doc.content?.replace(/<[^>]*>/g,'').trim());
        console.log('VERIFIED',n,doc.version,doc.content.length);
      }
    }
    d.appid=appid;save();
    continue;
  }
  const data=JSON.parse(read('snapshots/'+name+'.json'));
  if(!d.initial){d.initial=(await res('backup')).id;save();}
  if(!d.imported){
    let count=0;
    for(const [collection,rows] of Object.entries(data)){
      const expected=Object.fromEntries(rows.map(r=>[r._id,r]));
      assert.equal(Object.keys(expected).length,rows.length);
      if(!Object.keys(await exported(collection)).length){
        assert.equal((await res('import',{collection,rows})).imported,rows.length);
      }
      assert.equal(digest(await exported(collection)),digest(expected),collection+' mismatch');
      count+=rows.length;
    }
    d.imported={count,collections:Object.keys(data).length,hash:digest(data),backup:(await res('backup')).id};
    save();
  }
  console.log('VERIFIED',name,d.imported.count,d.imported.collections);
}
if(native){
  assert(db.bodytest.env!==db.meetup.env&&db.bodytest.project!==db.meetup.project&&db.bodytest.appid!==db.meetup.appid);
  const bindings=Object.fromEntries(names.map(name=>{
    const {env,appid,project}=db[name];
    return [env,{name,appid,project}];
  }));
  fs.writeFileSync(new URL('bindings.tmp',state),JSON.stringify(bindings));
  fs.renameSync(new URL('bindings.tmp',state),new URL('bindings.json',state));
}
function pass(value,label){
  if(!(value?.success||value?.ok)) throw Error(label+' '+String(value?.msg||value?.message||'failed').slice(0,140));
  console.log('PASS',label);
  return value;
}
async function bodytest({login,call,d}){
  const host=await login('host'),guest=await login('guest');
  const run=(token,fn,action,fields={})=>call(token,fn,{action,miniProgramEnvVersion:'develop',...fields});
  const records=(action,payload)=>run(host,'familyRecords',action,{payload});
  const pay=(token,action)=>run(token,'virtualPay',action,{productKey:'30d'});
  assert.equal((await call(host,'getOpenId',{OPENID:'spoof'})).openid,'local_bodytest_host');
  await call(host,'virtualPayNotify',{},404);
  assert.equal((await pay(guest,'createTestOrder')).ok,false);
  const access=pass(await records('getAccess'),'access');
  if(!access.premium)pass(await pay(host,'createTestOrder'),'sandbox purchase');
  assert.equal((await records('getAccess')).premium,true);
  assert.equal((await run(guest,'familyRecords','getAccess')).premium,false);
  const now=new Date().toISOString();
  const member={id:'dev-member',name:'Fixture',relationship:'self',updatedAt:now};
  const test={id:'dev-test',userId:member.id,testDate:now,updatedAt:now,userSnapshot:{id:member.id,name:'Fixture'},note:'测'.repeat(6000)};
  const sync=async changes=>pass(await records('syncChanges',{generation:1,cursor:0,changes}),'sync '+Object.keys(changes));
  await sync({members:[member]});
  const change=await sync({tests:[test]});
  assert.ok(change.delta.changes.tests.some(row=>row.id===test.id));
  assert.equal((await records('getRecoveryPage',{cursor:change.delta.cursor})).delta.changes.tests.length,0);
  assert.equal((await run(guest,'familyRecords','getRecoveryStatus')).hasCloudFamilyData,false);
  const snapshot={ACCOUNT_INFO:{fixture:true},FAMILY_MEMBERS:[member]};
  pass(await run(host,'familyDataSync','backup',{snapshot}),'family backup');
  assert.deepEqual((await run(host,'familyDataSync','restore')).data.snapshot,snapshot);
  assert.equal((await run(guest,'familyDataSync','restore')).ok,false);
  assert.ok((await pay(host,'getOrders')).data.length>0);
  assert.equal((await pay(guest,'getOrders')).data.length,0);
  d.family=true;save();
  console.log('PASS family recovery and user isolation');
}
async function meetup({login,call,d}){
  const host=await login('host'),guest=await login('guest'),other=await login('outsider');
  const run=(token,fn,$url,data={})=>call(token,fn,{$url,data});
  const ok=async(...args)=>pass(await run(...args),args[2]);
  const meeting=(route,data)=>ok(host,'meeting',route,data);
  assert.equal((await ok(host,'user','getOpenId')).openid,'local_meetup_host');
  assert.equal((await ok(host,'user','checkStatus')).exists,true);
  await ok(other,'user','login',{nickName:'New guest'});
  assert.equal((await run(other,'user','updateNickname',{nickName:'reject-fixture'})).success,false);
  await ok(other,'user','updateNickname',{nickName:'Fixture'});
  await meeting('getAppInit');
  const location={name:'Fixture',latitude:31.2,longitude:121.5};
  const future=days=>new Date(Date.now()+days*86400000).toISOString();
  const {meetingId}=await meeting('create',{title:'Local dev',description:'Fixture',meeting_time:future(2),
    location,isPrivate:false,is_vote_mode:true,vote_options:[{title:'Option',location_data:location}],deadline:future(1)});
  assert.ok(meetingId);
  const {data}=await meeting('getDetail',{meetingId});
  assert.equal(data.meeting._id,meetingId);
  const pollId=data.poll._id;
  assert.equal((await run(other,'vote','toggle',{pollId,optionId:1})).success,false);
  assert.equal((await run(guest,'meeting','join',{meetingId})).success,false);
  assert.equal((await ok(host,'vote','toggle',{pollId,optionId:1})).action,'vote');
  const poll=(await ok(host,'vote','getDetail',{meetingId})).data.poll;
  assert.ok(poll.options[0].voter_openids.includes('local_meetup_host'));
  await ok(host,'vote','finalize',{meetingId,winner:poll.options[0]});
  await ok(guest,'meeting','confirm',{meetingId,comment:'local fixture'});
  await meeting('activate',{meetingId});
  const arrival={meetingId,locationData:{latitude:31,longitude:121,status:'arrival'}};
  assert.equal((await call(other,'location',arrival)).success,false);
  pass(await call(guest,'location',arrival),'arrival');
  await meeting('getTrackView',{id:meetingId,meetingId});
  await ok(guest,'user','getAchievements');
  await ok(host,'user','getMates');
  await call(host,'notification',{$url:'internalDispatch',data:{type:'TEST',toUser:'guest'}},404);
  await ok(guest,'notification','getMessagesView');
  await ok(guest,'notification','markAllAsRead');
  assert.equal((await ok(guest,'notification','getMessagesView')).data.unreadCount,0);
  await meeting('archive',{id:meetingId,records:{}});
  d.meeting=true;save();
}
if(['bodytest','meetup','flow'].includes(command)){
  for(const [name,fn] of Object.entries({bodytest,meetup})){
    if(!['flow',name].includes(command))continue;
    try{await fn(entries[name])}catch(e){console.error(name,e.message.slice(0,180),e.stack.split('\n').find(l=>l.includes('projects-dev.mjs:')));process.exitCode=1;}
  }
}

async function verifyData({name,exported,d,res}){
  const data=JSON.parse(read('snapshots/'+name+'.json'));
  assert.equal(digest(data),d.imported.hash);
  let checked=0;
  for(const [collection,rows] of Object.entries(data)){
    const actual=await exported(collection);
    assert.equal(digest(actual),digest(Object.fromEntries(rows.map(row=>[row._id,row]))),collection);
    checked+=rows.length;
  }
  const all=await res('collections');
  assert.equal(all.next,'');
  assert.equal(all.items.reduce((count,c)=>count+Number(c.total),0),checked);
  assert.equal((await res('files')).items.length,0);
  console.log('SOURCE',name,checked,'unchanged of',d.imported.count);
  const active=await entries[name].owner('releases',{env_id:d.env});
  assert.equal(active.releases.find(r=>r.active)?.release_id,d.release);
  assert.ok((await res('backups')).items.some(row=>row.id===d.imported.backup));
  const {call,login}=entries[name];
  const who=await call(await login('host'),name==='bodytest'?'getOpenId':'user',{$url:'getOpenId'});
  assert.equal(who.openid,'local_'+name+'_host');
  console.log('ACTIVE',name,d.env,d.release);
}
async function isolation(one,two){
  const {d,owner,res,login}=one;
  const other=two.d;
  const token=await login('host');
  await two.call(token,two.name==='bodytest'?'getOpenId':'hello',{},401);
  await owner('functions/list',{env_id:other.env},404);
  await owner('rollback',{env_id:d.env,release_id:other.release},404);
  await res('export',{env_id:other.env,collection:'users'},404);
  await res('import',{env_id:other.env,collection:'dev_validation',rows:[{_id:'foreign'}]},404);
  await res('preview',{id:other.imported.backup},404);
  const rpc=await connect(relayURL,d.pat);
  try{
    await assert.rejects(rpc.rpc('workbench/remote/deploy.prepare',{env_id:other.env,files:one.bundle}),/HTTP 404/);
  }finally{rpc.close();}
  console.log('PASS owner, session, release, backup, read, write, Relay isolation',one.name);
}
async function drill(entry){
  const {name,d,owner,res,deploy,bundle,login,call}=entry;
  const needle={collection:'dev_validation',id:'roundtrip'};
  const before={app:name,stamp:Date.now()};
  const rows=await entry.exported(needle.collection);
  assert.ok(!rows.foreign);
  if(!rows.roundtrip)await res('create',{...needle,document:before});
  else await res('update',{...needle,document:before,revision:(await res('read',needle)).revision});
  const token=await login('host');
  const upload=async bytes=>api('/v1/'+d.env+'/storage/upload',{cloudPath:'migration/check.txt',base64:Buffer.from(bytes).toString('base64')},token);
  const file=await upload(name);
  const backup=await res('backup');
  d.drill={backup:backup.id,baseline:d.release};save();
  const read=()=>res('read',needle);
  await res('update',{...needle,document:{changed:true},revision:(await read()).revision});
  await api('/v1/'+d.env+'/storage/delete',{fileList:[file.fileID]},token);
  const preview=await res('preview',{id:backup.id});
  assert.equal(preview.conflicts,1);
  assert.equal(preview.missing,1);
  const result=await res('restore',{id:backup.id,token:preview.token,mode:'replace'});
  assert.equal(result.restored,2);
  assert.deepEqual(JSON.parse((await read()).text),{...before,_id:needle.id});
  const link=await api('/v1/'+d.env+'/storage/temp-url',{fileList:[file.fileID]},token);
  const url=new URL(link.fileList[0].tempFileURL);
  assert.equal(url.origin,base);
  assert.equal(await (await fetch(url,{redirect:'error'})).text(),name);
  const recovered=await res('preview',{id:backup.id});
  assert.equal(recovered.missing+recovered.conflicts,0);
  d.drill.unchanged=recovered.unchanged;save();
  console.log('PASS restore and full manifest verification',name,recovered.unchanged);
  const probe=name==='bodytest'?'getOpenId':'hello';
  const baseline=await call(token,probe,{});
  const canary=bundle.map(f=>f.path==='cloudfunctions/'+probe+'/index.js'?
    {...f,data_base64:Buffer.from('exports.main=async()=>({canary:true})').toString('base64')}:f);
  try{
    d.drill.canary=await deploy(canary);save();
    assert.equal((await call(token,probe,{})).canary,true);
  }finally{
    await owner('rollback',{env_id:d.env,release_id:d.release});
  }
  assert.deepEqual(await call(token,probe,{}),baseline);
  d.drill.rollback=true;save();
  console.log('PASS release rollback',name,d.release);
}
if(command==='drill'){
  for(const n of names)await isolation(entries[n],entries[names.find(k=>k!==n)]);
  for(const entry of Object.values(entries))await drill(entry);
}
if(command==='verify'){
  for(const entry of Object.values(entries))await verifyData(entry);
}
if(command==='ws'){
  process.env.MEETUP_SMOKE_STORAGE='1';
  const {d,login}=entries.meetup;
  const source=fs.readFileSync(path.join(os.homedir(),'WeChatProjects/miniprogram-meetup/server/vhttpd/smoke-realtime.mjs'),'utf8');
  assert.equal(createHash('sha256').update(source).digest('hex'),'f2bb7e89324f260ceae6f8b08780b8768555baafa16a8c733d67cb4120c90664');
  const actors={host:await login('host'),guest:await login('guest')};
  await api('/v1/'+d.env+'/realtime/ticket',{topic:'inbox'},await entries.bodytest.login('host'),null,401);
  // Local HTTP endpoints carry the environment. The WS connection uses the signed ticket.
  const exercise=source.slice(source.indexOf('const sockets'))
    .replace("origin.replace(/^http/, 'ws')",JSON.stringify(base.replace('http:','ws:')))
    .replaceAll('AbortSignal.timeout(5000)','AbortSignal.timeout(15000)');
  const AsyncFunction=Object.getPrototypeOf(async()=>{}).constructor;
  await new AsyncFunction('assert','origin','actors',exercise)(assert,base+'/v1/'+d.env,actors);
  d.realtime=true;save();
}

// Full reset is deliberately separate from the platform's non-pruning restore.
// Bind the operation to the exact reviewed development diff, including row versions.
async function plan({name,d,res,exported}){
  const snapshot=JSON.parse(read('snapshots/'+name+'.json'));
  assert.equal(digest(snapshot),d.imported.hash);
  const all=await res('collections');
  assert.equal(all.next,'');
  const extra=[], changes={};
  for(const {collection_name:collection} of all.items){
    const rows=await exported(collection);
    const baseline=new Map((snapshot[collection]||[]).map(r=>[r._id,r]));
    for(const [id,row] of Object.entries(rows)){
      const existing=baseline.get(id);
      if(existing && digest(existing)===digest(row))continue;
      if(!existing)extra.push({collection,id,hash:digest(row)});
      changes[collection]=(changes[collection]||0)+1;
    }
  }
  const {items:files,next}=await res('files');
  assert.ok(!next && files.every(f=>f.path==='migration/check.txt'));
  const preview=await res('preview',{id:d.imported.backup});
  const approval=digest({env:d.env,preview,files,extra});
  console.log(name,'extra',extra.length,'changes',changes,'baseline missing/conflicts',preview.missing,preview.conflicts,'digest',approval);
  return {preview,files,extra,approval};
}
if(['plan','clean'].includes(command)){
  for(const entry of Object.values(entries)){
    const {d,res}=entry;
    const {preview,files,extra,approval}=await plan(entry);
    if(command!=='clean'||!process.argv.slice(3).includes(approval))continue;
    d.beforeClean=(await res('backup')).id;save();
    await res('restore',{id:d.imported.backup,token:preview.token,mode:'replace'});
    for(const {collection,id,hash} of extra){
      const {revision,text}=await res('read',{collection,id});
      assert.equal(digest(JSON.parse(text)),hash);
      await res('remove',{collection,id,revision});
    }
    for(const file of files)await res('delete',file);
    await verifyData(entry);
    d.verified=true;save();
  }
}

if(command==='call'){
  const [, , ,name,role,fn,payload='{}']=process.argv;
  assert.ok(names.includes(name) && ['host','guest','outsider'].includes(role));
  assert.ok(/^[a-zA-Z][a-zA-Z0-9_-]*$/.test(fn));
  const {call,login}=entries[name];
  const result=await call(await login(role),fn,JSON.parse(payload));
  console.log(JSON.stringify(result,null,2));
}

if(command==='gray-data'){
  const {verifyGrayData}=await import('./gray-data.mjs');
  await verifyGrayData({entries,api,read,digest});
}

if(command==='gray-phone'){
  const {phoneData}=await import('./gray-phone.mjs');
  await phoneData(entries);
}

export async function resumeManualMeeting(env){
  assert.equal(entries.meetup.d.env,env);
  const {manualMeeting}=await import('./gray-phone.mjs');
  return (await manualMeeting(entries.meetup))._id;
}
