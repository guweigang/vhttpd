import assert from 'node:assert/strict';
import {createRequire} from 'node:module';
import fs from 'node:fs';
import os from 'node:os';
import {setTimeout as delay} from 'node:timers/promises';

async function post(c,path,data,status=200){
  const r=await fetch(c.origin+path,{method:'POST',redirect:'error',signal:AbortSignal.timeout(20000),
    headers:{'content-type':'application/json',authorization:'Bearer '+c.session},body:JSON.stringify(data)});
  assert.equal(r.status,status,c.name+' '+path+' '+(data.$url||'')+' HTTP '+r.status);
  return r.json();
}
async function paired(c){
  const device={name:c.name,origin:c.origin};
  device.session=(await post(device,'/auth/login',{code:c.code})).token;
  assert(device.session);
  await post(device,'/auth/login',{code:c.code},401);
  return device;
}

// Fresh module graph and empty wx storage per client, actual Bodytest restoration code.
async function restore(root,c){
  const app=root+'/bodytest/miniprogram/';
  const load=createRequire(app+'app.js');
  const ts=load(os.homedir()+'/WeChatProjects/miniprogram-meetup/miniprogram/node_modules/typescript');
  const memory=new Map();
  globalThis.wx={
    getAccountInfoSync:()=>({miniProgram:{envVersion:'develop'}}),
    getStorageSync:k=>memory.get(k),setStorageSync:(k,v)=>memory.set(k,structuredClone(v)),
    getStorageInfoSync:()=>({keys:[...memory.keys()]}),removeStorageSync:k=>memory.delete(k)
  };
  const who=(await post(c,'/functions/getOpenId',{})).result.openid;
  assert(who==='local_bodytest_host');
  const state={globalData:{openid:who}};
  globalThis.getApp=()=>state;
  const modules=new Map();
  function compile(file){
    if(modules.has(file))return modules.get(file);
    const out={};
    modules.set(file,out);
    const js=ts.transpileModule(fs.readFileSync(file,'utf8'),{compilerOptions:{
      target:ts.ScriptTarget.ES2020,module:ts.ModuleKind.CommonJS}}).outputText;
    const req=createRequire(file);
    new Function('exports','require',js)(out,id=>{
      if(id==='./CloudBackend')return {backendStorageKey:k=>k,callBackendFunction:({name,data})=>post(c,'/functions/'+name,data)};
      if(fs.existsSync(new URL(id+'.ts','file://'+file)))return compile(new URL(id+'.ts','file://'+file).pathname);
      return req(id);
    });
    return out;
  }
  try{
    const service=compile(app+'services/FamilyRecordsService.ts').FamilyRecordsService;
    assert(!(await service.getState()).members.length);
    assert(await service.recoverExistingCloudData());
    const first=await service.getState();
    assert(first.members.length&&first.tests.length&&first.tests.every(t=>first.members.some(m=>m.id===t.userId)));
    assert(await service.recoverExistingCloudData());
    assert(JSON.stringify(first)===JSON.stringify(await service.getState()),'repeat restore changed data');
    return first;
  }finally{
    delete load.cache[load.resolve('./gray-wx')];
    delete globalThis.wx;
    delete globalThis.getApp;
  }
}

export async function exerciseDual({root,clients,peers,WebSocket,manual,resumeId}){
  const first=await paired(clients[0]),second=await paired(peers[0]);
  assert(first.session!==second.session);
  const a=await restore(root,first),b=await restore(root,second);
  assert(JSON.stringify(a)===JSON.stringify(b),'device snapshots differ');
  console.log('PASS separate Bodytest stores, repeat restore',a.members.length,a.tests.length);
  const host=await paired(clients[1]),guest=await paired(peers[1]);
  const call=async(c,fn,route,data={})=>{
    const {result}=await post(c,'/functions/'+fn,route?{$url:route,data}:data);
    assert(result?.success===true,fn+' '+route);
    return result;
  };
  for(const [c,role] of [[host,'host'],[guest,'guest']]){
    assert((await call(c,'user','getOpenId')).openid==='local_meetup_'+role);
  }
  await post({...guest,session:first.session},'/functions/user',{$url:'getOpenId'},401);
  const sockets=[];
  async function subscribe(c,topic,meetingId){
    const {ticket}=await post(c,'/realtime/ticket',{topic,meetingId});
    const socket=new WebSocket(c.origin.replace('http:','ws:')+'/realtime');
    sockets.push(socket);
    const events=[];
    socket.on('open',()=>socket.send(JSON.stringify({type:'subscribe',ticket})));
    socket.on('error',()=>socket.terminate());
    socket.on('message',raw=>events.push(JSON.parse(raw)));
    async function wait(collection){
      const end=Date.now()+8000;
      while(Date.now()<end){
        const i=events.findIndex(e=>collection?e.type==='changed'&&e.collection===collection:e.type==='subscribed');
        if(i>=0){events.splice(i,1);return}
        await delay(25);
      }
      throw Error('WS missing '+(collection||'subscribed'));
    }
    await wait();
    return wait;
  }
  const create=async title=>(await call(host,'meeting','create',{title,meeting_time:new Date(Date.now()+86400000).toISOString(),
    isPrivate:true,is_private:true,is_vote_mode:false,location:{name:'灰度测试点',latitude:31.245,longitude:121.49}})).meetingId;
  try{
    if(manual){
      const id=resumeId??await create('双机真机验收');
      assert(id);
      const preview=(await call(guest,'meeting','getInvitePreview',{meetingId:id})).data;
      assert(preview.is_private&&!preview.location&&!preview.meeting_time);
      return id;
    }
    const meetingId=await create('双端自动验收');
    assert(meetingId);
    const ref={meetingId},track={id:meetingId,meetingId};
    const invite=(await call(guest,'meeting','getInvitePreview',ref)).data;
    assert(invite.is_private&&!invite.location&&!invite.meeting_time&&!invite._openid);
    const inboxA=await subscribe(host,'inbox'),inboxB=await subscribe(guest,'inbox');
    const groupA=await subscribe(host,'meeting',meetingId);
    const deny=()=>post(guest,'/realtime/ticket',{topic:'meeting',meetingId},404);
    await deny();
    assert((await call(guest,'meeting','confirm',ref)).status==='pending');
    await Promise.all([groupA('attendees'),inboxA('notifications')]);
    await deny();
    await post(guest,'/functions/meeting',{$url:'getTrackView',data:track},404);
    const approval={meetingId,targetOpenid:'local_meetup_guest',status:'accepted'};
    assert.equal((await post(guest,'/functions/meeting',{$url:'handleAttendeeStatus',data:approval})).result.success,false);
    await call(host,'meeting','handleAttendeeStatus',approval);
    await Promise.all([groupA('attendees'),inboxB('notifications')]);
    const groupB=await subscribe(guest,'meeting',meetingId);
    for(const c of [host,guest]){
      const messages=(await call(c,'notification','getMessagesView',{page:1,pageSize:20})).data.messages;
      assert(messages.some(row=>row.meetingId===meetingId));
      const detail=(await call(c,'meeting','getDetail',ref)).data;
      assert(detail.attendees.length===2);
    }
    console.log('PASS private invite, pending denial, approval, both inbox and member updates');
    const update=(c,n)=>call(c,'location','',{meetingId,locationData:{latitude:31.245+n*.001,longitude:121.49+n*.001,
      status:'onroad',eta:{duration:5+n,distance:600+n*100}}});
    await Promise.all([update(host,0),update(guest,1)]);
    for(const wait of [groupA,groupB]){
      await wait('tracking_sessions');await wait('tracking_sessions');
    }
    for(const c of [guest,host]){
      const {locations}=(await call(c,'meeting','getTrackView',track)).data.sessions[0];
      assert(locations.local_meetup_host.eta.distance===600&&locations.local_meetup_guest.eta.distance===700);
      assert(Math.abs(locations.local_meetup_guest.latitude-31.246)<1e-6&&locations.local_meetup_host.latitude===31.245);
    }
    console.log('PASS WS Hub simultaneous coordinates + ETA visible on both clients');

  }finally{for(const s of sockets)s.close()}
}
