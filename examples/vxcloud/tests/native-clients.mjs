// Launched only by dev-projects.sh --client-test. Two isolated mini-program
// runtimes per app, real HTTP/WS, temporary PollyDB, no phone login or external requests.
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import vm from 'node:vm';
import {createRequire} from 'node:module';
import assert from 'node:assert/strict';
import {setTimeout as delay} from 'node:timers/promises';

const state=process.argv[2];
assert(/^\/tmp\/vxdev\.[a-zA-Z0-9]+\/clients$/.test(state));
const profiles=JSON.parse(fs.readFileSync(path.join(state,'dev.json')));
const broker=fs.readFileSync(path.join(state,'broker'),'utf8').trim();
const ts=createRequire(path.join(os.homedir(),'WeChatProjects/miniprogram-bodytest/package.json'))('typescript');
const origin='http://127.0.0.1:21541';
const plain=v=>JSON.parse(JSON.stringify(v));
const sockets=new Set();
const root=path.resolve('.runtime/native-apps');
function device(name,role,cache=new Map()){
  const app=path.join(root,name,'miniprogram');
  const base=origin+'/v1/'+profiles[name].env;
  const frames=[],requests=[],globalData={openid:null};
  const instance={globalData},badges=[];
  const wx={
    async setTabBarBadge({index,text}){badges.push([index,Number(text)])},
    async removeTabBarBadge({index}){badges.push([index,0])},
    getAccountInfoSync:()=>({miniProgram:{envVersion:'develop'}}),
    getSystemInfoSync:()=>({platform:'devtools'}),
    getStorageSync:k=>structuredClone(cache.get(k)),
    setStorageSync:(k,v)=>cache.set(k,structuredClone(v)),
    getStorageInfoSync:()=>({keys:[...cache.keys()]}),
    removeStorageSync:k=>cache.delete(k),
    login:opts=>opts.success({code:broker+'.'+role}),
    async request(opts){
      try{
        assert(opts.url.startsWith(base+'/'));
        requests.push(opts.data?.action||opts.data?.$url||opts.url.slice(base.length));
        const r=await fetch(opts.url,{method:'POST',redirect:'error',headers:opts.header,
          body:JSON.stringify(opts.data),signal:AbortSignal.timeout(15000)});
        opts.success({data:await r.json(),statusCode:r.status});
      }catch(e){opts.fail(e)}
    },
    connectSocket({url}){
      assert.equal(url,origin.replace('http:','ws:')+'/realtime');
      const socket=new WebSocket(url);
      sockets.add(socket);
      socket.onclose=()=>sockets.delete(socket);
      return {
        onOpen:fn=>socket.addEventListener('open',fn),
        onMessage:fn=>socket.addEventListener('message',e=>{
          const message=JSON.parse(e.data);
          frames.push([message.type,message.collection]);
          fn(e);
        }),
        onError:fn=>socket.addEventListener('error',fn),
        onClose:fn=>socket.addEventListener('close',fn),
        send:({data})=>socket.send(data),close:()=>socket.close()
      };
    }
  };
  const modules=new Map();
  const ctx=vm.createContext({wx,App:opts=>Object.assign(instance,opts,{globalData}),getApp:()=>instance,console,setTimeout,clearTimeout});
  function load(rel){
    const file=['.ts','.js','/index.ts',''].map(ext=>path.resolve(app,rel+ext)).find(f=>fs.existsSync(f)&&fs.statSync(f).isFile());
    assert(file?.startsWith(app+'/')&&!fs.lstatSync(file).isSymbolicLink(),'Invalid client import '+rel);
    if(modules.has(file))return modules.get(file).exports;
    const mod={exports:{}};
    modules.set(file,mod);
    if(file===path.join(app,'config/development.ts'))return mod.exports={endpoint:base,namespace:profiles[name].env+':'};
    const source=fs.readFileSync(file,'utf8');
    const js=file.endsWith('.js')?source:ts.transpileModule(source,{compilerOptions:{
      target:ts.ScriptTarget.ES2022,module:ts.ModuleKind.CommonJS,esModuleInterop:true}}).outputText;
    vm.runInContext('(function(module,exports,require){'+js+'\n})',ctx,{filename:file})(mod,mod.exports,
      id=>load(path.relative(app,path.resolve(path.dirname(file),id))));
    return mod.exports;
  }
  return {load,base,cache,requests,frames,globalData,instance,badges};
}

async function bodytest(){
  function client(role='host',cache){
    const d=device('bodytest',role,cache);
    d.records=d.load('services/FamilyRecordsService').FamilyRecordsService;
    d.cloud=d.load('services/CloudSyncService').CloudSyncService;
    return d;
  }
  const a=client(),b=client(),other=client('guest');
  await a.records.bootstrap();
  const payment=a.load('services/VirtualPaymentService').VirtualPaymentService;
  await payment.createTestOrder('30d');
  const member={id:'member-a',name:'Device A',relationship:'self'};
  const test={id:'test-a',userId:member.id,testDate:new Date().toISOString(),userSnapshot:member,note:'sync-070'};
  for(let i=0;i<6;i++){
    if(i) await a.records.mutate('deleteAll',{});
    member.id=test.userId='member-'+i;
    test.id='test-'+i;
    await a.records.mutate('putMember',member);
    await a.records.mutate('putTest',test);
    assert((await a.cloud.backup()).found);
  }
  const original=await a.records.getState();
  assert.equal(b.cache.size,0);
  assert(await b.records.recoverExistingCloudData());
  assert.equal(b.globalData.openid,a.globalData.openid);
  assert(b.requests.includes('getRecoveryPage'));
  const verify=async dev=>{
    const copy=await dev.records.getState();
    assert.equal(copy.members.length,1);
    assert.equal(copy.tests.length,1);
    assert.deepEqual(plain(copy.members),plain(original.members));
    assert.deepEqual(plain(copy.tests),plain(original.tests));
  };
  await verify(b);
  assert((await b.cloud.restore()).found);
  await verify(b);
  await verify(client('host',b.cache));
  assert.equal(await other.records.recoverExistingCloudData(),false);
  assert.equal((await other.records.getState()).members.length,0);
  console.log('PASS bodytest independent caches, recovery, settings restore, restart, deduplication and other account isolation');
}

async function until(predicate,description){
  const limit=Date.now()+10000;
  while(!predicate()){
    assert(Date.now()<limit,'Timed out: '+description);
    await delay(25);
  }
}
async function meetup(){
  async function client(role){
    const d=device('meetup',role);
    const api=d.load('core/infrastructure/MeetupVhttpd');
    api.configureMeetupVhttpd(d.base);
    d.call=async(name,$url,data={})=>{
      const result=await api.callMeetupVhttpd(name,{$url,data});
      assert(result.success,$url+': '+result.msg);
      return result;
    };
    const {openid}=await d.call('user','getOpenId');
    await d.call('user','login',{nickName:role});
    d.load('app');
    const State=d.load('core/infrastructure/AppStateManager');
    d.instance.state=new State(d.instance);
    Object.assign(d.globalData,{isLoggedIn:true,userInfo:{_openid:openid}});
    d.counts=[];
    d.instance.state.subscribe('unreadCount',count=>d.counts.push(count));
    d.watch=()=>{
      d.instance.startGlobalUnreadWatcher(openid);
      return ()=>{
        d.instance._unreadUnsubscribe?.();
        d.instance._unreadUnsubscribe=undefined;
      };
    };
    d.changed=()=>d.frames.filter(([type,col])=>type==='changed'&&col==='notifications').length;
    return d;
  }
  const a=await client('host'),b=await client('guest'),c=await client('outsider');
  const stopC=c.watch();
  let stopA=a.watch();
  try{
    await until(()=>a.counts.length&&c.counts.length,'initial subscription');
    const baseline=a.counts.at(-1);
    const future=new Date(Date.now()+86400000).toISOString();
    async function join(){
      const {meetingId}=await a.call('meeting','create',{title:'Local notification test',meeting_time:future,is_vote_mode:true,isPrivate:false,deadline:future});
      assert((await b.call('meeting','join',{meetingId})).joined);
      return meetingId;
    }
    const id=await join();
    await until(()=>a.changed()>0&&a.counts.at(-1)===baseline+1,'changed frame and unread count');
    const inbox=async()=> (await a.call('notification','getMessagesView',{page:1,pageSize:20})).data.messages;
    const item=(await inbox()).find(m=>m.meetingId===id);
    assert.equal(item.type,'NEW_MEMBER_JOINED');
    assert.equal((await b.call('meeting','join',{meetingId:id})).joined,false);
    assert((await a.call('notification','markRead',{notificationId:item._id})).changed);
    await until(()=>a.changed()>=2&&a.counts.at(-1)===baseline,'read receipt');
    stopA();
    const missed=await join();
    const before=a.counts.length;
    stopA=a.watch();
    await until(()=>a.counts.length>before&&a.counts.at(-1)===baseline+1,'offline catch-up');
    assert.equal((await inbox()).filter(m=>m.meetingId===missed).length,1);
    const prior=a.changed();
    await join();
    await until(()=>a.changed()>prior&&a.counts.at(-1)===baseline+2,'resumed delivery');
    assert.deepEqual(a.badges,a.counts.map(n=>[2,n]));
    assert.equal(a.globalData.unreadCount,baseline+2);
    // Match the two-phone call flow with the recipient continuously connected.
    const location={name:'Fixture',latitude:31.2,longitude:121.5};
    const {meetingId}=await a.call('meeting','create',{title:'Local call',meeting_time:future,
      location,isPrivate:false,is_vote_mode:false});
    await b.call('meeting','confirm',{meetingId,comment:'local fixture'});
    await a.call('meeting','activate',{meetingId});
    const stopB=b.watch();
    try{
      await until(()=>b.counts.length>0,'receiver ready');
      const unread=b.counts.at(-1), frames=b.changed(), connections=sockets.size;
      const result=await a.call('meeting','callAllMembers',{meetingId});
      assert.equal(result.count,1);
      await until(()=>b.changed()>frames&&b.counts.at(-1)===unread+1,'live call notification');
      assert.equal(sockets.size,connections);
      assert.deepEqual(b.badges.at(-1),[2,unread+1]);
      const messages=(await b.call('notification','getMessagesView',{page:1,pageSize:20})).data.messages;
      assert.equal(messages.filter(m=>m.meetingId===meetingId&&m.type==='ONE_CLICK_CALL').length,1);
      console.log('PASS meetup ONE_CLICK_CALL changed frame and receiver badge');
    }finally{stopB()}
    assert.equal(c.changed(),0);
    assert.deepEqual(c.counts,[0]);
    console.log('PASS meetup real WS Hub, unread changes',a.counts.join(' -> '),'read receipt, offline catch-up, reconnect and bystander isolation');
  }finally{stopA();stopC()}
}
for(const test of [bodytest,meetup]){
  try{await test()}catch(err){console.error(test.name,err.stack);process.exitCode=1}
  finally{for(const socket of sockets)socket.close()}
}
