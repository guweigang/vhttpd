import {collectionAccess} from './collection-access.mjs';
import {transfer} from "./debug-transfer.mjs";
import {transactionOperation} from './debug-transactions.mjs';
import {audited} from './operations.mjs';
import {hmacSha256,timingSafeEqual,decryptSecret} from './crypto.mjs';
import {VxCloudError} from './config.mjs';
import {requireOwnedEnv} from './control-plane.mjs';
import {createCloudInvoker} from './cloud/runtime.mjs';
import {resourceOperation,unpack} from './cloud/proxy.mjs';

function sign(key,payload) {
  return Buffer.from(hmacSha256(key,'vxcloud/debug/v1/'+payload)).toString('hex');
}

// Only delivered by vhttpd to the selected takeover carrier, never to the phone.
export function debugGrant(config,env,identity,requestId) {
  const payload = Buffer.from(JSON.stringify({
    env:env.envId,project:env.projectId,requestId,expires:Date.now()+30000,
    APPID:identity.APPID,OPENID:identity.OPENID,UNIONID:identity.UNIONID
  })).toString('base64');
  return payload+'.'+sign(config.masterKey,payload);
}

export async function debugResource(ctx,config,tenant,userId,{env_id,grant,operation}) {
  const [payload,mac,...extra] = String(grant || '').split('.');
  const denied = () => new VxCloudError('DEBUG_GRANT_INVALID',403);
  if (!payload || payload.length>4096 || !mac || extra.length || !timingSafeEqual(mac,sign(config.masterKey,payload))) throw denied();
  const claim = JSON.parse(Buffer.from(payload,'base64').toString());
  if (claim.env!==env_id || !claim.OPENID || claim.expires<=Date.now()) throw denied();
  const env = await requireOwnedEnv(ctx.runtime.db,userId,env_id,config);
  if (env.status!=='active' || env.project_id!==claim.project || (env.wx_app_id || env.project_id)!==claim.APPID || claim.expires<=Date.now()) throw denied();
  if (!operation || typeof operation!=='object') throw new VxCloudError('INVALID_PARAM');
  const audit = (name,work)=>audited(ctx.runtime.db,config,env,userId,'relay',claim.requestId,
    'debug.write',{name},work);
  if (['transaction','database'].includes(operation.type)) {
    config={...config,collectionAccess:await collectionAccess(ctx.runtime.db,claim.project,claim.env,config)};
  }
  if (operation.type==='transaction') {
    const result = await transactionOperation(ctx,config,claim,userId,operation);
    return ctx.json({result},200);
  }
  const storage = tenant.storageForEnvironment(env.project_id,env_id);
  if (operation.type==="transfer") return ctx.json({result:await transfer(ctx,config,claim,storage,operation,audit)},200);
  const gateway = operation.type === 'openapi' && tenant.openApiForEnvironment({
    projectId:env.project_id, envId:env_id, wxAppId:env.wx_app_id,
    wxAppSecret:env.wx_app_secret_enc ? decryptSecret(env.wx_app_secret_enc,config.masterKey,'env:'+env_id+':wx_secret') : '',
  });
  // Audit before the Relay adapter serializes a WeChat refusal as an SDK error.
  const openApi = gateway && ((scope, method, input) => {
    const call = () => gateway(scope, method, input);
    return method === 'subscribeMessage.send' ? audit(method,call) : call();
  });
  const invoke = createCloudInvoker({debugResource:cloud=>async ()=>{
    return resourceOperation(cloud,unpack(operation));
  }},env_id,{storage, openApi});
  const run = () => invoke('debugResource',{},claim,ctx.runtime,{
    ...config,partitionAppId:env.project_id,functionTimeoutMs:Math.min(config.functionTimeoutMs,claim.expires-Date.now())
  });
  const method = operation.type==='database' ? operation.steps?.[operation.steps.length-1]?.[0] : operation.method;
  const write = ['add','set','update','remove','uploadFile','deleteFile'].includes(method);
  const result = write ? await audit(method,run) : await run();
  return ctx.json({result},200);
}
