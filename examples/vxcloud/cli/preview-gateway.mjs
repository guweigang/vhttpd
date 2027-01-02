import http from 'node:http';
import {once} from 'node:events';
import {WebSocket,WebSocketServer} from 'ws';
import {nonce} from './preview-session.mjs';

// One listener, one immutable target. Never forward phone headers, paths or
// credentials to an arbitrary host. Role mapping is only supplied by local fixtures.
export async function gateway({host,port,target,session,fixture}){
  const tickets=new Map(), sockets=new Map(), files=new Map();
  // Signed loopback downloads need a LAN URL. Bind the temporary handle to the
  // issuing device epoch and never put its URL or signature into the event log.
  function rewrite(value,owner,valid){
    if(typeof value==='string'&&value.startsWith(target+'/storage/file/')){
      const url=new URL(value);
      if(!url.href.startsWith(target+'/storage/file/')||!url.searchParams.has('signature'))return '';
      const handle='/file/'+nonce();
      if(files.size>=256)files.delete(files.keys().next().value);
      files.set(handle,{url,owner,valid});
      return 'http://'+host+':'+server.address().port+handle;
    }
    if(value&&typeof value==='object')for(const k of Object.keys(value))value[k]=rewrite(value[k],owner,valid);
    return value;
  }

  const server=http.createServer({requestTimeout:20000},async(req,res)=>{
    const route=req.url, login=route==='/auth/login';
    let d,epoch,allowed=false;
    function send(status,data){
      if(allowed)session.record(d?.slot||'-',route,status,data?.requestId);
      res.writeHead(status,{'content-type':'application/json','cache-control':'no-store'});
      res.end(JSON.stringify(data));
    }
    const deny=(status=403)=>send(status,{error:{code:'PREVIEW_DENIED'}});
    try{
      if(req.headers.host!==host+":"+server.address().port||!session.alive()||req.headers.origin)return deny();
      if(req.method==='GET'){
        const item=files.get(route);
        if(!item?.valid())return deny();
        const response=await fetch(item.url,{redirect:'error',signal:AbortSignal.timeout(18000)});
        if(!response.ok)return deny();
        const bytes=Buffer.from(await response.arrayBuffer());
        if(!item.valid())return deny();
        session.record(item.owner.slot,'/storage/download',200);
        res.writeHead(200,{'content-type':'application/octet-stream','cache-control':'no-store','x-content-type-options':'nosniff'});
        return res.end(bytes);
      }
      if(req.method!=='POST')return deny();
      const fn=/^\/functions\/([a-zA-Z][\w-]{0,63})$/.exec(route)?.[1];
      allowed=login||Boolean(fn)||['/storage/upload','/storage/delete','/storage/temp-url'].includes(route)||
        (fixture?.realtime&&['/gray/invite','/realtime/ticket'].includes(route));
      if(!allowed)return deny(404);
      if(!login){
        d=session.devices.find(x=>x.token&&req.headers.authorization==='Bearer '+x.token);
        if(!d)return deny(401);
        epoch=d.epoch;
      }
      let length=0;
      const chunks=[];
      for await(const chunk of req){
        if((length+=chunk.length)>(login?1024:15*1024*1024))return deny(413);
        chunks.push(chunk);
      }
      let body=JSON.parse(Buffer.concat(chunks).toString());
      if(login){
        d=session.claim(fixture?body.code:req.headers['x-preview-code']);
        if(!d)return deny(401);
        epoch=d.epoch;
        body={code:fixture?fixture.login(d.slot):body.code};
      }
      const valid=()=>session.alive()&&epoch===d.epoch;
      if(!valid())return deny(401);
      d.last=Date.now();
      const platform=req.headers['x-gray-platform'];
      d.platform=['ios','android','ohos','harmonyos','devtools'].includes(platform)?platform:'unknown';
      if(route==='/gray/invite')return send(200,fixture.invite(d.slot));
      if(fixture&&!fixture.allow(fn,body))return deny();
      const response=await fetch(target+route,{method:'POST',redirect:'error',signal:AbortSignal.timeout(18000),
        headers:{'content-type':'application/json',...(login?{}:{authorization:'Bearer '+d.upstream})},body:JSON.stringify(body)});
      const data=await response.json();
      if(!valid())return deny(401);
      if(login){
        if(!response.ok||!data.token||!Number.isFinite(data.expiresAt))return deny(401);
        d.upstream=data.token;
        d.token=nonce();
        return send(200,{token:d.token,slot:d.slot,expiresAt:Math.min(session.limit,data.expiresAt)});
      }
      if(response.status===401)d.token=d.upstream=undefined;
      if(route==='/realtime/ticket'&&data.ticket){
        const key=nonce();
        tickets.set(key,{ticket:data.ticket,d,valid});
        setTimeout(()=>tickets.delete(key),30000).unref();
        data.ticket=key;
      }
      send(response.status,rewrite(data,d,valid));
    }catch{if(!res.headersSent)deny(502);else res.destroy()}
  });
  server.maxConnections=32;
  if(fixture?.realtime){
    const ws=new WebSocketServer({server,path:'/realtime',maxPayload:2048,perMessageDeflate:false});
    ws.on('connection',socket=>{
      socket.on('error',()=>socket.terminate());
      const timer=setTimeout(()=>socket.terminate(),10000);
      socket.once('message',raw=>{
        clearTimeout(timer);
        let msg;
        try{msg=JSON.parse(String(raw))}catch{return socket.terminate()}
        const grant=tickets.get(msg?.ticket);
        if(!grant?.valid()||msg.type!=='subscribe')return socket.terminate();
        tickets.delete(msg.ticket);
        sockets.set(socket,grant.d);
        const upstream=new WebSocket(fixture.realtime,{handshakeTimeout:5000});
        upstream.on('error',()=>socket.terminate());
        upstream.once('open',()=>upstream.send(JSON.stringify({type:'subscribe',ticket:grant.ticket})));
        upstream.on('message',m=>{
          if(!grant.valid())return socket.terminate();
          try{
            const e=JSON.parse(String(m));
            if(['subscribed','changed'].includes(e.type)){
              const collection=['notifications','attendees','tracking_sessions','meetings','polls'].includes(e.collection)?e.collection:'-';
              grant.d.last=Date.now();
              session.record(grant.d.slot,'WS '+e.type+' '+collection,200);
            }
            if(socket.readyState===WebSocket.OPEN)socket.send(String(m));
          }catch{socket.terminate()}
        });
        socket.once('close',()=>{sockets.delete(socket);upstream.terminate()});
        upstream.once('close',()=>socket.close());
      });
    });
  }
  server.listen(port,host);
  await once(server,'listening');
  return {
    port:server.address().port,
    drop(d){
      for(const [id,file] of files)if(file.owner===d)files.delete(id);
      for(const [s,owner] of sockets)if(d===owner)s.terminate();
    },
    close(){for(const s of sockets.keys())s.terminate();server.close();server.closeAllConnections()}};
}
