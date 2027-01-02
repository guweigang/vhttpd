// Private, short-lived bridge for the two local projects-dev fixtures only.
import http from 'node:http';
import fs from 'node:fs';
import os from 'node:os';
import {fileURLToPath} from 'node:url';
import {createRequire} from 'node:module';
import {randomBytes,randomInt} from 'node:crypto';
import assert from 'node:assert/strict';
import {once} from 'node:events';
import {connect} from '../cli/relay.mjs';
import {build} from './gray-build.mjs';
const {WebSocket,WebSocketServer}=createRequire(new URL('../cli/package.json',import.meta.url))('ws');
process.umask(0o077);
const host=process.argv[2]||'127.0.0.1';
assert(host==='127.0.0.1'||(/^(192\.168\.|10\.|172\.(1[6-9]|2\d|3[01])\.)/.test(host)&&
  Object.values(os.networkInterfaces()).flat().some(x=>x.address===host)));
const state=fileURLToPath(new URL('../.runtime/projects-dev/',import.meta.url));
const read=file=>fs.readFileSync(state+file,'utf8').trim();
const db=JSON.parse(read('dev.json'));
assert.notEqual(db.bodytest.env,db.meetup.env);
const prepared=process.argv.find(x=>x.startsWith('--prepared='))?.slice(11);
if(prepared!==undefined)assert(/^gray-[a-f0-9]{16}$/.test(prepared));
const run=prepared?prepared.slice(5):randomBytes(8).toString('hex');
const root=fileURLToPath(new URL('../.runtime/gray-'+run,import.meta.url));
const expires=Date.now()+3600000;
const nonce=()=>randomBytes(32).toString('hex');
const pin=()=>String(randomInt(10000000,100000000));
const core='http://127.0.0.1:21341';
const apps=['bodytest','meetup'];
const resources=['/storage/upload','/storage/delete','/storage/temp-url'];
const dual=process.argv.includes('--dual');
const resume=process.argv.includes('--resume');
assert(!resume||(dual&&!process.argv.includes('--check')));
const clients=[];
const peers=[];
let invite, manualStarted=false;
function resetPair(c){
  do{c.code=pin()}while([...clients,...peers].some(other=>other!==c&&other.code===c.code));
  c.tries=0;c.token=c.upstream=null;
}
const prepare=process.argv.includes('--prepare');
assert(!(prepare&&prepared));
if(!prepared)fs.mkdirSync(root);
else fs.mkdirSync(root+'/started');
async function start(name,index){
  const d=db[name], port=(dual?21353:21351)+index, origin='http://'+host+':'+port;
  const target=core+'/v1/'+d.env;
  const relay=await connect('ws://127.0.0.1:21342/relay',d.pat);
  try{
    const {environments}=await relay.rpc('workbench/remote/envs.list');
    assert(environments.length===1 && environments.some(e=>e.env_id===d.env && e.env_name==='dev' &&
      e.wx_app_id===name && e.project_id===d.project && e.active_release_id===d.release && e.public_base_url===target));
  }finally{relay.close()}
  const config={name,origin,env:d.env,run,dual};
  if(prepared){
    const raw=fs.readFileSync(root+'/'+name+'/miniprogram/gray-config.js','utf8');
    assert.equal(raw,'module.exports = '+JSON.stringify(config));
  }else build(root,config);
  if(prepare)return;
  const meetup=name==='meetup';
  const functions=meetup?['user','meeting','vote','notification','location','hello']:['getOpenId','virtualPay','familyRecords','familyDataSync'];
  const client={name,origin,code:pin(),tries:0};
  client.role='host';
  client.slot='A';
  clients.push(client);
  const devices=[client];
  if(dual){
    const peer={name,origin,role:meetup?'guest':'host',slot:'B'};
    resetPair(peer);
    peers.push(peer);
    devices.push(peer);
  }
  const tickets=new Map(), files=new Map();
  const server=http.createServer({requestTimeout:20000},async(req,res)=>{
    const route=req.url;
    const reported=req.headers['x-gray-platform'];
    const platform=!manualStarted?'probe':
      ['ios','android','ohos','harmonyos','devtools'].includes(reported)?reported:'unknown';
    function send(status,data){
      res.writeHead(status,{'content-type':'application/json','cache-control':'no-store'});
      res.end(JSON.stringify(data));
    }
    const deny=(status=403)=>send(status,{error:{code:'GRAY_DENIED'}});
    try{
      if(req.headers.host!==origin.slice(7)||Date.now()>=expires)return deny();
      if(req.method==='GET'&&files.has(route)){
        const response=await fetch(files.get(route),{redirect:'error'});
        if(!response.ok)return deny();
        res.writeHead(200,{'content-type':'application/octet-stream','cache-control':'no-store','x-content-type-options':'nosniff'});
        return res.end(Buffer.from(await response.arrayBuffer()));
      }
      const login=route==='/auth/login';
      const device=devices.find(c=>c.token&&req.headers.authorization==='Bearer '+c.token);
      if(meetup&&dual&&device&&route==='/gray/invite'&&req.method==='POST'&&invite){
        return send(200,{id:invite,role:device.role});
      }
      if(req.method!=='POST'||!(login||resources.includes(route)||functions.some(f=>route==='/functions/'+f)||
        (meetup&&route==='/realtime/ticket')))return deny(404);
      if(!login&&!device)return deny(401);
      let length=0;
      const chunks=[];
      for await(const chunk of req){
        if((length+=chunk.length)>(login?1024:15*1024*1024))return deny(413);
        chunks.push(chunk);
      }
      let body=JSON.parse(Buffer.concat(chunks).toString());
      const active=login?devices.find(c=>c.code&&body.code===c.code):device;
      if(login){
        if(client.tries++>=10||!active)return deny(401);
        active.code=null;
        body={code:read('broker')+'.'+active.role};
      }
      if(route==='/functions/virtualPay'&&!['getProduct','getProducts','getOrders','getEntitlement','createTestOrder'].includes(body.action))return deny();
      const response=await fetch(target+route,{method:'POST',redirect:'error',signal:AbortSignal.timeout(18000),
        headers:{'content-type':'application/json',...(login?{}:{authorization:'Bearer '+active.upstream})},body:JSON.stringify(body)});
      let data=await response.json();
      if(login&&response.ok&&data.token){
        active.upstream=data.token;
        active.token=nonce();
        data={token:active.token,slot:active.slot,expiresAt:Math.min(expires,data.expiresAt)};
      }else if(login)return deny(401);
      if(route==='/realtime/ticket'&&data.ticket){
        const key=nonce();
        tickets.set(key,{ticket:data.ticket,slot:active.slot,platform});
        setTimeout(()=>tickets.delete(key),30000).unref();
        data={...data,ticket:key};
      }
      const rewrite=value=>{
        if(typeof value==='string'&&value.startsWith(target+'/storage/file/')){
          const key='/file/'+nonce();
          files.set(key,value);
          return origin+key;
        }
        if(value&&typeof value==='object')for(const k of Object.keys(value))value[k]=rewrite(value[k]);
        return value;
      };
      send(response.status,rewrite(data));
      const line=[new Date().toISOString(),name,platform,route,response.status];
      if(route.startsWith('/functions/')&&typeof data.requestId==='string'&&/^[a-zA-Z0-9_.:-]{1,128}$/.test(data.requestId)){
        line.push(data.requestId);
      }
      if(dual)line.push('device='+active.slot);
      fs.appendFileSync(root+'/events.log',line.join(' ')+'\n');
      console.log(line.join(' '));
    }catch{if(!res.headersSent)deny(502);else res.destroy()}
  });
  server.maxConnections=32;
  if(meetup){
    const ws=new WebSocketServer({server,path:'/realtime',maxPayload:2048,perMessageDeflate:false});
    ws.on('connection',socket=>{
      socket.on('error',()=>socket.terminate());
      const timer=setTimeout(()=>socket.terminate(),10000);
      socket.once('message',raw=>{
        clearTimeout(timer);
        let msg;
        try{msg=JSON.parse(raw)}catch{return socket.terminate()}
        const grant=tickets.get(msg?.ticket);
        const ticket=grant?.ticket;
        if(!ticket||msg.type!=='subscribe')return socket.terminate();
        tickets.delete(msg.ticket);
        const upstream=new WebSocket('ws://127.0.0.1:21341/realtime',{handshakeTimeout:5000});
        upstream.on('error',()=>socket.terminate());
        upstream.once('open',()=>upstream.send(JSON.stringify({type:'subscribe',ticket})));
        upstream.on('message',m=>{
          if(dual){
            const event=JSON.parse(String(m));
            if(['subscribed','changed'].includes(event.type)){
              const collection=['notifications','attendees','tracking_sessions','meetings','polls'].includes(event.collection)?event.collection:'-';
              fs.appendFileSync(root+'/ws.log',[new Date().toISOString(),name,grant.platform,grant.slot,event.type,collection].join(' ')+'\n');
            }
          }
          if(socket.readyState===WebSocket.OPEN)socket.send(String(m));
        });
        socket.once('close',()=>upstream.terminate());
        upstream.once('close',()=>socket.close());
      });
    });
  }
  server.listen(port,host);
  await once(server,'listening');
}

async function smoke(){
  for(const client of clients){
    const {name,origin,code}=client;
    async function post(route,data,status=200,token=client.token){
      const result=await fetch(origin+route,{method:'POST',headers:{authorization:'Bearer '+token},
        body:JSON.stringify(data),redirect:'error',signal:AbortSignal.timeout(20000)});
      assert.equal(result.status,status,name+' '+route+' '+result.status);
      return result.json();
    }
    await post('/api/console/vman',{},404);
    await post('/auth/login',{code:'invalid'},401);
    const session=await post('/auth/login',{code});
    assert(session.token!==client.upstream&&session.expiresAt>Date.now());
    await post('/auth/login',{code},401);
    const fn='/functions/'+(name==='meetup'?'user':'getOpenId');
    const data={$url:'getOpenId'};
    await post(fn,data,401,clients.find(c=>c!==client).token||'foreign');
    assert.equal((await post(fn,data)).result.openid,'local_'+name+'_host');
    if(name==='meetup'){
      const {ticket}=await post('/realtime/ticket',{topic:'inbox'});
      const ws=new WebSocket(origin.replace('http:','ws:')+'/realtime');
      ws.on('open',()=>ws.send(JSON.stringify({type:'subscribe',ticket})));
      const [message]=await once(ws,'message',{signal:AbortSignal.timeout(8000)});
      ws.close();
      assert.equal(JSON.parse(message).type,'subscribed');
    }else await post('/functions/virtualPay',{action:'createOrder'},403);
    const file=await post('/storage/upload',{cloudPath:'gray/'+run+'.txt',base64:Buffer.from(run).toString('base64')});
    try{
      const {fileList}=await post('/storage/temp-url',{fileList:[file.fileID]});
      assert(fileList[0].tempFileURL.startsWith(origin+'/file/'));
      assert.equal(await (await fetch(fileList[0].tempFileURL,{redirect:'error'})).text(),run);
    }finally{await post('/storage/delete',{fileList:[file.fileID]})}
  }
  for(const [index,c] of clients.entries()){
    const other=clients[1-index];
    const denied=await fetch(c.origin+'/storage/temp-url',{method:'POST',headers:{authorization:'Bearer '+other.token},body:'{}'});
    assert.equal(denied.status,401);
  }
  for(const c of clients){
    resetPair(c);
  }
}
try{
  for(const [i,name] of apps.entries())await start(name,i);
  if(prepare)process.exit(0);
  await smoke();
  if(dual){
    const {exerciseDual}=await import('./gray-dual.mjs');
    const resumeId=resume?await (await import('./projects-dev.mjs')).resumeManualMeeting(db.meetup.env):undefined;
    invite=await exerciseDual({resumeId,root,clients,peers,WebSocket,manual:!process.argv.includes('--check')});
    for(const c of [...clients,...peers])resetPair(c);
  }
  if(process.argv.includes('--check')){
    const {exercise}=await import('./gray-client.mjs');
    for(const client of clients)await exercise(root,client);
  }
  console.log('PASS',new Date(expires).toISOString());
  if(process.argv.includes('--check'))process.exit(0);
  fs.writeFileSync(root+'/manual-start',new Date().toISOString(),{flag:'wx'});
  manualStarted=true;
  for(const c of [...clients,...peers])console.log(c.name,c.slot,'pair',c.code);
  setTimeout(()=>process.exit(0),expires-Date.now());
}catch(e){console.error(e.stack);process.exit(1)}
