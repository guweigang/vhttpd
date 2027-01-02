import http from 'node:http';
import fs from 'node:fs';
import {pathToFileURL} from 'node:url';
import {vault} from './vault.mjs';
import {service} from './service.mjs';
import {timingSafeEqual} from 'node:crypto';

export function listener(worker,token){
  if(!/^[a-f0-9]{64}$/.test(token))throw Error('PRIVATE_TOKEN_REQUIRED');
  const expected=Buffer.from('Bearer '+token);
  const server=http.createServer({requestTimeout:5000},async(req,res)=>{
    const send=(status,value)=>{
      res.writeHead(status,{'content-type':'application/json','cache-control':'no-store'});
      res.end(JSON.stringify(value));
    };
    const auth=Buffer.from(req.headers.authorization||'');
    if(req.method!=='POST'||req.headers.origin||auth.length!==expected.length||!timingSafeEqual(auth,expected))return send(403,{});
    try{
      const parts=[];let size=0;
      for await(const part of req){
        if((size+=part.length)>600000)return send(413,{});
        parts.push(part);
      }
      const b=JSON.parse(Buffer.concat(parts));
      if(req.url==='/control')return send(200,worker.control(b.scope,b.body));
      if(req.url==='/open')return send(200,worker.open(b));
      if(req.url==='/finish')return send(200,worker.finish(b));
      send(404,{});
    }catch(e){
      const codes=['INVALID_SCOPE','INVALID_ACTION','INVALID_SOURCE','INVALID_SDK','UNSAFE_SOURCE','INVALID_PATH','SOURCE_LIMIT',
        'KEY_REQUIRED','SOURCE_CHANGED','STALE_UPLOAD','STALE_SESSION','REVISION_MISMATCH','BUSY','EXPIRED','UNPAIRED','LEASE_LIMIT','INVALID_SLOT'];
      send(400,{error:codes.includes(e.message)?e.message:'PREVIEW_FAILED'});
    }
  });
  const timer=setInterval(worker.expire,10000);
  server.on('close',()=>{clearInterval(timer);worker.close()});
  return server;
}
if(process.argv[1]&&pathToFileURL(process.argv[1]).href===import.meta.url){
  process.umask(0o077);
  const e=process.env;
  const worker=service({root:e.VXCLOUD_CI_SOURCES,keys:vault(e.VXCLOUD_CI_VAULT,e.VXCLOUD_CI_KEY_FILE),base:e.VXCLOUD_PUBLIC_BASE_URL});
  const server=listener(worker,fs.readFileSync(e.VXCLOUD_PREVIEW_TOKEN_FILE,'utf8').trim());
  server.listen(Number(e.VXCLOUD_PREVIEW_PORT||21480),'127.0.0.1');
  for(const sig of ['SIGINT','SIGTERM'])process.once(sig,()=>{worker.close();server.close();server.closeAllConnections()});
}
