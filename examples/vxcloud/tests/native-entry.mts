// Dedicated Wi-Fi listener for two dev projects. No console, Relay, static files or debug login.
import fs from 'node:fs';
import {readPlatformConfig,VxCloudError,parseJsonBody} from '../lib/config.mjs';
import {createTenantRuntime,defaultExchangeWechatCode} from '../lib/tenant-runtime.mjs';
import {applicationFor,fixtureWechat} from './projects-entry.mts';
import {websocket} from '../.runtime/shared-dev/meetup-hub.mjs';

const config=readPlatformConfig(process.env);
const host=process.env.VXCLOUD_NATIVE_HOST;
const origin='http://'+host+':21471';
const root=process.env.VXCLOUD_PROJECTS;
const credentials={
  bodytest:'/miniprogram-bodytest/server/.runtime/credentials.json',
  meetup:'/miniprogram-meetup/server/vhttpd/.runtime/wechat-auth.json'
};
const runtime=new Map();
function tenant(binding,id){
  const {name,project,appid}=binding;
  if(!runtime.has(id)){
    runtime.set(id,createTenantRuntime(config,{
      applicationFor:(p,e,a)=>{
        if(p!==project||e!==id||a!==appid)throw new VxCloudError('NOT_FOUND',404);
        return applicationFor(p,e,name);
      },
      wechatRequest:fixtureWechat,
      exchangeCode:async(code,app,_,signal)=>{
        if(app!==appid||!/^[\w-]{8,128}$/.test(code))return {};
        const c=JSON.parse(fs.readFileSync(root+credentials[name],'utf8'));
        const expected=name==='meetup'?c.appid:c.WECHAT_APP_ID;
        const secret=name==='meetup'?c.appSecret:c.WECHAT_APP_SECRET;
        if(expected!==app||!secret)throw new VxCloudError('WECHAT_NOT_CONFIGURED',503);
        return defaultExchangeWechatCode(code,app,secret,signal);
      }
    }));
  }
  return runtime.get(id);
}
async function http(ctx){
  const fail=(code='NOT_FOUND',status=404)=>ctx.json({error:{code},requestId:ctx.runtime.requestId},status);
  const match=/^\/v1\/(env_[a-z0-9]+)(\/.*)$/.exec(ctx.path);
  if(!match||!host||ctx.headers.origin||ctx.headers.host!==host+':21471'||!config.dataRoot.endsWith('/native-dev/data'))return fail();
  try{
    const [,id,route]=match;
    const binding=JSON.parse(fs.readFileSync(config.dataRoot+'/../bindings.json','utf8'))[id];
    if(!binding||!Object.hasOwn(credentials,binding.name))return fail();
    const {rows}=await ctx.runtime.db.query("SELECT env_id FROM wcp_envs WHERE env_id=$1 AND project_id=$2 AND wx_app_id=$3 AND name='dev' AND status='active'",[id,binding.project,binding.appid]);
    if(rows.length!==1)return fail();
    if(binding.name==='bodytest'&&route==='/functions/virtualPay'&&
      !['getProduct','getProducts','getOrders','getEntitlement','createTestOrder'].includes(parseJsonBody(ctx).action))return fail();
    // Only rewrite signed links belonging to this development environment.
    const prefix='/v1/'+id+'/storage/file/';
    const request={
      method:ctx.method,headers:ctx.headers,query:ctx.query,body:ctx.body,runtime:ctx.runtime,
      bodyText:(...args)=>ctx.bodyText(...args),header:(...args)=>ctx.header(...args),text:(...args)=>ctx.text(...args),
      json:(value,status)=>ctx.json(JSON.parse(JSON.stringify(value).replaceAll(config.publicBaseURL+prefix,origin+prefix)),status)
    };
    return await tenant(binding,id).handleRequest(request,id,route);
  }catch(e){
    return e instanceof VxCloudError?fail(e.code,e.status):fail('INTERNAL_ERROR',500);
  }
}
export default {http,websocket};
