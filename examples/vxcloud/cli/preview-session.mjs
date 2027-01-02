import http from 'node:http';
import {randomBytes,randomInt} from 'node:crypto';
import {once} from 'node:events';

export const nonce=()=>randomBytes(32).toString('hex');
const minute=60000;
export function session({generate,ci,now=Date.now,onDrop=()=>{},onStop=()=>{}}){
  const start=now(), limit=start+4*60*minute;
  let end=start+60*minute, stopped=false, failures=0, blocked=0, seq=0;
  let phase='idle', image='', version=0, message='';
  const events=[], devices=['A','B'].map(slot=>({slot,epoch:0}));
  function record(slot,action,status,requestId=''){
    events.push({seq:++seq,time:now(),slot,action,status,
      requestId:/^[a-zA-Z0-9_.:-]{1,128}$/.test(requestId)?requestId:''});
    if(events.length>200)events.shift();
  }
  function rotate(d){
    onDrop(d);
    d.epoch++;
    d.token=d.upstream=d.last=d.platform=undefined;
    const old=d.code;
    do{d.code=String(randomInt(10000000,100000000))}while(old===d.code||devices.some(x=>x!==d&&x.code===d.code));
    d.deadline=now()+10*minute;
  }
  devices.forEach(rotate);
  function claim(code){
    if(!alive()||blocked>now())return;
    const d=devices.find(x=>x.code&&x.code===code&&x.deadline>now());
    if(!d){
      if(++failures>=10){blocked=now()+minute;failures=0}
      return;
    }
    d.code=null;
    return d;
  }
  function stop(){
    if(stopped)return;
    stopped=true;
    image='';
    devices.forEach(d=>{onDrop(d);d.epoch++;d.token=d.upstream=d.code=null});
    onStop();
  }
  function alive(){return !stopped&&now()<end}
  function command(action,slot,engine,body){
    if(!alive())throw Error('EXPIRED');
    if(ci&&(action==='keyImport'||action==='keyRemove')){
      if(phase==='building'||phase==='pending')throw Error('BUSY');
      ci.update(body);
      devices.forEach(rotate);
      image='';phase='idle';version++;
    }else if(action==='rotate'){
      const d=devices.find(d=>d.slot===slot);
      if(!d)throw Error('INVALID_SLOT');
      rotate(d);
      blocked=failures=0;
    }else if(action==='renew'){
      if(end>=limit)throw Error('LEASE_LIMIT');
      end=Math.min(end+30*minute,limit);
    }else if(action==='generate'||action==='confirm'){
      if(phase==='building'||(phase==='pending')!==(action==='confirm'))throw Error('BUSY');
      const useCI=action==='generate'&&engine==='ci';
      if(useCI&&!ci?.status().configured)throw Error('KEY_REQUIRED');
      phase='building';message='';image='';
      Promise.resolve().then(()=>useCI?ci.generate():generate(action)).then(result=>{
        if(!alive())return;
        if(result.pending){phase='pending';return}
        image=result.image;version++;phase='ready';
        record('-','preview.ready',200);
      }).catch(err=>{
        phase='failed';
        message=useCI?(err.message==='CI_IP'?'生成失败，请核对微信代码上传 IP 白名单':'生成失败，请检查 miniprogram-ci、上传密钥、出口 IP 白名单及项目配置'):err.code==='ENOENT'?'未找到 wechatide 或二维码文件':'生成失败，请检查开发者工具登录状态、预览权限和本地项目';
        record('-','preview.failed',502);
      });
    }else if(action==='stop')stop();
    else if(action!=='status')throw Error('INVALID_ACTION');
    if(action!=='status')record(action==='rotate'?slot:'-','preview.'+action,200);
  }
  function view(cursor,known){
    return {ci:ci?.status(),phase,message,version,image:known===version?undefined:image,end,limit,now:now(),stopped,
      devices:devices.map(({slot,code,deadline,token,last,platform})=>({slot,code:code&&deadline>now()?code:null,
        deadline:Math.min(deadline,end),paired:Boolean(token),last,platform})),
      cursor:seq,events:events.filter(e=>e.seq>cursor)};
  }
  return {keyChallenge:()=>ci.challenge(),devices,claim,record,command,view,alive,stop,limit};
}

// Only the browser on this machine can open the control plane. The LAN data port
// never accepts admin commands. Each grant is single use and bound to a fresh challenge.
export async function control({env,origin,port,session,verify}){
  if(!/^(https:\/\/[a-z0-9.-]+|http:\/\/(127\.0\.0\.1|localhost))(:\d{1,5})?$/.test(origin))throw Error('控制台地址无效');
  let challenge=nonce(), key, expires=0;
  const server=http.createServer({requestTimeout:5000},async(req,res)=>{
    const send=(status,obj)=>{res.writeHead(status,{'content-type':'application/json','cache-control':'no-store'});res.end(JSON.stringify(obj))};
    if(req.headers.host!=='127.0.0.1:'+server.address().port||req.headers.origin!==origin||req.url!=='/preview')return send(403,{});
    res.setHeader('access-control-allow-origin',origin);
    if(req.method==='OPTIONS'){
      res.setHeader('access-control-allow-methods','POST');
      res.setHeader('access-control-allow-headers','content-type');
      res.setHeader('access-control-allow-private-network','true');
      return send(204,{});
    }
    if(req.method!=='POST'||req.headers['content-type']!=='application/json')return send(403,{});
    try{
      let raw='';
      for await(const chunk of req){raw+=chunk;if(raw.length>24576)return send(413,{})}
      const body=JSON.parse(raw);
      if(body.env_id!==env||!session.alive())return send(403,{});
      if(body.action==='challenge')return send(200,{challenge});
      if(body.action==='connect'){
        if(body.challenge!==challenge)return send(403,{});
        challenge=nonce();
        const ok=await verify({env_id:env,origin,challenge:body.challenge,proof:body.proof,until:body.until});
        if(!ok||!session.alive())return send(403,{});
        key=nonce();expires=Date.now()+45000;
        return send(200,{key});
      }
      if(!key||key!==body.key||Date.now()>=expires)return send(401,{});
      if(body.action==='keyChallenge')return send(200,session.keyChallenge());
      session.command(body.action,body.slot,body.engine,body);
      send(200,session.view(Number(body.cursor)||0,body.version));
    }catch(err){send(400,{error:err.message==='LEASE_LIMIT'?'LEASE_LIMIT':'CONTROL_FAILED'})}
  });
  server.maxConnections=12;
  server.listen(port,'127.0.0.1');
  await once(server,'listening');
  return server;
}
