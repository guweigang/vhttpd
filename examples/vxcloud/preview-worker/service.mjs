import {partition} from './vault.mjs';
import {sourceStore} from './source.mjs';
import {nonce,session} from '../cli/preview-session.mjs';
import {runContainer} from './runner.mjs';

function fail(code){throw Error(code)}
const idPattern=/^[a-f0-9]{64}$/;
function image(data){
  if(!Buffer.isBuffer(data)||data.length<16||data.length>512000)fail('INVALID_QR');
  const type=data.readUInt16BE(0)===0xffd8&&data.readUInt16BE(data.length-2)===0xffd9?'jpeg':
    data.subarray(0,8).toString('hex')==='89504e470d0a1a0a'&&data.subarray(-8,-4).toString()==='IEND'?'png':null;
  if(!type)fail('INVALID_QR');
  return 'data:image/'+type+';base64,'+data.toString('base64');
}

export function service({root,keys,base,build=runContainer}){
  if(!/^https:\/\/[a-z0-9.-]+(:[0-9]{1,5})?$/.test(base))fail('HTTPS_REQUIRED');
  const store=sourceStore(root);
  const current=new Map(), runs=new Map(), inflight=new Map(),building=new Set();
  function expire(){
    store.expire();
    for(const {s,scope} of current.values())if(!s.alive()||!keys.has(scope))s.stop();
    for(const [k,v] of inflight)if(v.until<Date.now())inflight.delete(k);
  }
  function create(id,scope,revision){
    if(current.size>=128||building.size>=2||building.has(scope.appid))fail('BUSY');
    const run=nonce();
    const abort=new AbortController();
    const s=session({
      onStop(){
        abort.abort();runs.delete(run);current.delete(id);
      },
      async generate(){
        if(building.size>=2||building.has(scope.appid)||abort.signal.aborted)fail('BUSY');
        building.add(scope.appid);
        let key;
        try{
          key=keys.read(scope);
          const data=await build({scope,origin:base+'/preview/'+run,run,bytes:store.read(id),key,signal:abort.signal});
          return {image:image(data)};
        }finally{key?.fill(0);building.delete(scope.appid)}
      }
    });
    const entry={s,scope,run,revision};
    current.set(id,entry);runs.set(run,entry);
    return entry;
  }
  function control(scope,body){
    expire();
    const id=partition(scope),op=body.action;
    let entry=current.get(id);
    if(['begin','part','commit','discard'].includes(op)){
      const result=store.receive(id,scope,body);
      if(op==='discard'||op==='commit'&&result.revision!==entry?.revision)entry?.s.stop();
      return result;
    }
    const source=store.info(id);
    const configured=keys.has(scope);
    if(op==='generate'){
      if(!configured)fail('KEY_REQUIRED');
      if(!source||source.revision!==body.revision)fail('SOURCE_CHANGED');
      if(!entry&&body.run)fail('STALE_SESSION');
      if(!entry)entry=create(id,scope,source.revision);
    }else if(!['status','rotate','renew','stop'].includes(op))fail('INVALID_ACTION');
    if(op!=='status'&&body.run!==entry?.run&&!(op==='generate'&&!body.run&&entry?.s.view(0).phase==='idle'))fail('STALE_SESSION');
    if(op!=='status'&&!entry)fail('EXPIRED');
    if(entry){
      entry.s.command(op,body.slot);
      if(op==='stop')entry=null;
    }
    const same=entry&&body.run===entry.run;
    const view=entry?entry.s.view(same?Number(body.cursor)||0:0,same?body.version:-1):
      {phase:'idle',version:0,devices:[],events:[],cursor:0};
    if(view.phase==='failed')view.message='云端构建失败，请检查上传密钥、出口 IP 白名单、编译配置和构建服务';
    return {...view,run:entry?.run||'',source,configured,scope};
  }

  // Only vhttpd can open/finish requests. Never accept a phone-supplied env or OpenID.
  function open({run,route,token,code,platform}){
    const entry=runs.get(run);
    if(!entry?.s.alive()||!keys.has(entry.scope))fail('EXPIRED');
    const {s,scope}=entry;
    const login=route==='/auth/login';
    if(!login&&!/^\/(?:functions\/[a-zA-Z][\w-]{0,63}|storage\/(upload|delete|temp-url)|realtime\/ticket)$/.test(route))fail('INVALID_ACTION');
    if(inflight.size>=2048)fail('BUSY');
    const d=login?s.claim(code):s.devices.find(d=>d.token&&d.token===token);
    if(!d)fail('UNPAIRED');
    const ticket=nonce();
    d.platform=['ios','ohos','android','devtools','harmonyos'].includes(platform)?platform:'unknown';
    d.last=Date.now();
    inflight.set(ticket,{entry,d,epoch:d.epoch,route,until:Date.now()+90000});
    return {scope,ticket,upstream:login?undefined:d.upstream};
  }
  function finish({ticket,status,requestId,upstream,expiresAt}){
    const value=inflight.get(ticket);
    inflight.delete(ticket);
    if(!value||value.until<Date.now())fail('EXPIRED');
    const {entry:{s},d,epoch,route}=value;
    if(!s.alive()||d.epoch!==epoch)fail('UNPAIRED');
    s.record(d.slot,route,status,requestId);
    if(route==='/auth/login'&&status===200){
      if(!idPattern.test(upstream)||!Number.isFinite(expiresAt))fail('UNPAIRED');
      d.upstream=upstream;d.token=nonce();
      return {token:d.token,slot:d.slot,expiresAt:Math.min(expiresAt,s.limit)};
    }
    if(status===401){d.token=d.upstream=null;d.epoch++}
    return {ok:true};
  }
  return {control,open,finish,expire,close(){for(const {s} of current.values())s.stop()}};
}
