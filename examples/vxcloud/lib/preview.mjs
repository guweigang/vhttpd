import {requireOwnedEnv} from './control-plane.mjs';
import {VxCloudError} from './config.mjs';
import {hmacSha256,timingSafeEqual} from './crypto.mjs';

// Browser and PAT must independently authenticate as the owner of this dev environment.
// No console cookies, access tokens or phone pairing secrets cross the local control link.
export async function previewGrant(db,config,owner,body,verify=false){
  const {env_id,challenge,origin}=body;
  if(!/^[a-f0-9]{64}$/.test(String(challenge)) || typeof challenge!=='string' ||
    typeof origin!=='string'||! /^(https:\/\/[a-z0-9.-]+|http:\/\/(127\.0\.0\.1|localhost))(:\d{1,5})?$/.test(origin))
    throw new VxCloudError('INVALID_PREVIEW_REQUEST',400);
  const env=await requireOwnedEnv(db,owner,env_id,config);
  if(env.env_name!=='dev'||env.status!=='active')throw new VxCloudError('PREVIEW_DEV_ONLY',403);
  const now=Date.now(), until=verify?body.until:now+60000;
  const input=JSON.stringify(['vx-preview-v1',owner,env.project_id,env.env_id,env.wx_app_id,origin,challenge,until]);
  const proof=Buffer.from(hmacSha256(config.masterKey,input)).toString('hex');
  if(!verify)return {proof,until};
  if(!Number.isSafeInteger(until)||until<=now||until>now+60000||
     typeof body.proof!=='string'||!timingSafeEqual(proof,body.proof))
    throw new VxCloudError('PREVIEW_FORBIDDEN',403);
  return {verified:true,project_id:env.project_id,wx_app_id:env.wx_app_id};
}
