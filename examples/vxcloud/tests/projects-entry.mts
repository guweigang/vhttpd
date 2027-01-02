// This test entrypoint runs only with the private loopback launcher.
import {createVxCloudApp} from '../app.mts';
import {readPlatformConfig} from '../lib/config.mjs';
import {issueTicket, publishResult, websocket, routes, validMeetingId} from '../.runtime/shared-dev/meetup-hub.mjs';
import {VxCloudError} from '../lib/config.mjs';

export function applicationFor(project, env, app) {
  if(app==='bodytest') return {
    // Sync and quota claims contend on the same per-account metadata document.
    retryableTransaction: (name,action) => name==='familyRecords'
      && ['syncChanges','claimMember','claimTest'].includes(action)
  };
  if(app!=='meetup') return;
  const actor=identity=>({...identity,APPID:project});
  return {
    // Only the pure location read/merge/write transaction is replayable.
    retryableTransaction: name => name === 'location',
    ticket:(ctx,identity)=>issueTicket(ctx,{driver:'pgsql',identity:actor(identity)},env),
    publish:info=>publishResult(env,{...info,identity:actor(info.identity)}),
    async authorize(runtime,identity,name,event) {
      const route=event.$url;
      if(name==='hello')return;
      if(!Object.hasOwn(routes,name)||!routes[name].includes(route))throw new VxCloudError('NOT_FOUND',404);
      if(['getHomeList','getHomeView'].includes(route))event.data={...event.data,isAll:false};
      if(!['getDetail','getTrackView','updateDeparture','getParticipants'].includes(route))return;
      const id=route==='getTrackView'?event.data?.id||event.id:event.data?.meetingId;
      if(!validMeetingId(id))throw new VxCloudError('INVALID_PARAM',400);
      const {rows}=await runtime.db.query(`SELECT doc_id FROM wcf_documents WHERE app_id=$1 AND env_id=$2
        AND collection_name='attendees' AND body->>'meeting_id'=$3 AND body->>'_openid'=$4
        AND body->>'status' IN ('accepted','joined','voted') LIMIT 1`,[project,env,id,identity.OPENID]);
      if(!rows.length)throw new VxCloudError('NOT_FOUND',404);
    },
  };
}

let handler;
async function projects(ctx) {
  const key=process.env.VXCLOUD_DEV_BROKER;
  if (!key || !['http://127.0.0.1:21341','http://127.0.0.1:21541'].includes(process.env.VXCLOUD_PUBLIC_BASE_URL)) throw Error('local only');
  if(!handler) {
    globalThis.fetch=async(url,req)=>{
      if(url!=='http://127.0.0.1:19887/internal/exchange') throw Error('External requests disabled');
      const {code}=JSON.parse(req.body);
      if(!['a','b'].some(c=>code===c+key.slice(1))) throw Error('Invalid local grant');
      return {ok:true,json:async()=>({credential:code,account:code.slice(0,24)})};
    };
    handler=createVxCloudApp({...readPlatformConfig(process.env),localFixtureConsole:true},{
      applicationFor,
      exchangeCode:async(code,app)=>{
        if(!code.startsWith(key+'.')) return {};
        const role=code.slice(key.length+1);
        if (!['host','guest','outsider'].includes(role)) return {};
        return {openid:'local_'+app+'_'+role,session_key:'dev-only',unionid:''};
      },
      wechatRequest:fixtureWechat
    });
  }
  return handler(ctx);
}

export {jobs,app_startup} from '../app.mts';
export default {http:projects,websocket};

export async function fixtureWechat(url,options){
  const body=JSON.parse(options.body);
  const json=data=>({status:200,text:async()=>JSON.stringify(data)});
  if(url==='https://api.weixin.qq.com/cgi-bin/stable_token')return json({access_token:'fixture',expires_in:7200});
  if(url.endsWith('/wxa/msg_sec_check?access_token=fixture'))return json({errcode:0,result:{suggest:body.content==='reject-fixture'?'risky':'pass'}});
  if(url.endsWith('/cgi-bin/message/subscribe/send?access_token=fixture'))return json({errcode:0});
  if(url.endsWith('/wxa/getwxacode?access_token=fixture'))return {status:200,arrayBuffer:async()=>Buffer.from('89504e470d0a1a0a','hex')};
  throw Error('No external API in dev');
}
