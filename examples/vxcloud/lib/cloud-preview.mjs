import {requireOwnedEnv} from './control-plane.mjs';
import {auditEnvironment} from './operations.mjs';
import {VxCloudError} from './config.mjs';

const deny=(code,status=403)=>{throw new VxCloudError('PREVIEW_'+code,status)};
async function worker(config,path,value){
  if(!/^[a-f0-9]{64}$/.test(config.previewToken||''))deny('DISABLED',503);
  let result;
  try{
    const response=await fetch('http://127.0.0.1:'+config.previewPort+'/'+path,{
      method:'POST',redirect:'error',headers:{'content-type':'application/json',authorization:'Bearer '+config.previewToken},
      body:JSON.stringify(value)
    });
    result=JSON.parse(await response.text());
    if(response.status!==200&&!result.error)throw Error();
  }catch{deny('UNAVAILABLE',503)}
  if(result.error)deny(result.error,['EXPIRED','UNPAIRED'].includes(result.error)?401:400);
  return result;
}
async function resolve(db,config,owner,envId){
  const e=await requireOwnedEnv(db,owner,envId,config);
  if(e.env_name!=='dev'||e.status!=='active')deny('DEV_ONLY');
  if(!/^wx[a-f0-9]{16}$/i.test(e.wx_app_id||'')||!e.wx_app_secret_enc)deny('APPID_REQUIRED',400);
  return {owner,project:e.project_id,env:e.env_id,appid:e.wx_app_id};
}
export async function cloudControl(ctx,config,owner,body,channel='console'){
  const scope=await resolve(ctx.runtime.db,config,owner,body.env_id);
  const allowed=channel==='relay'?['begin','part','commit']:['status','generate','stop','renew','rotate','discard'];
  if(!allowed.includes(body.action))deny('INVALID_ACTION',400);
  const perform=()=>worker(config,'control',{scope,body});
  const result=['status','part','begin'].includes(body.action)?await perform():
    await auditEnvironment(ctx,config,owner,channel,'preview.'+body.action,{env_id:scope.env},perform);
  return ctx.json(result,200);
}

// The public path contains only a random build-session identifier. Authorize
// every operation again and withhold the upstream mini-program session token.
export async function cloudPhone(ctx,config,runtime,run,route){
  if(ctx.method!=='POST')deny('METHOD',405);
  ctx.setHeader?.('cache-control','no-store');
  const login=route==='/auth/login';
  const requestId=ctx.runtime.requestId;
  const read=k=>ctx.headers?.[k]||'';
  const {ticket,scope,upstream}=await worker(config,'open',{run,route,
    code:login?read('x-preview-code'):'',platform:read('x-gray-platform'),
    token:/^Bearer ([a-f0-9]{64})$/.exec(read('authorization'))?.[1]||''});
  let result,status=500,finished=false;
  try{
    const actual=await resolve(ctx.runtime.db,config,scope.owner,scope.env);
    if(actual.project!==scope.project||actual.appid!==scope.appid)deny('STALE');
    const sub={method:'POST',path:route,body:ctx.body,bodyText:(...args)=>ctx.bodyText(...args),
      query:ctx.query,runtime:ctx.runtime,header:(...args)=>ctx.header(...args),headers:login?{}:{authorization:'Bearer '+upstream},
      json:(payload,code=200)=>{status=code;return payload},
      text:(text,code=200)=>{status=code;return JSON.parse(text)}};
    result=await runtime.handleRequest(sub,scope.env,route);
    finished=true;
    const receipt=await worker(config,'finish',{ticket,status,requestId,
      ...(login?{upstream:result.token,expiresAt:result.expiresAt}:{})});
    return ctx.json(login?{...receipt,requestId}:result,status);
  }catch(error){
    if(!finished)await worker(config,'finish',{ticket,status:error.status||500,requestId}).catch(()=>{});
    throw error;
  }
}
