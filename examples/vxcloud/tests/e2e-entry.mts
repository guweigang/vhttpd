import {createVxCloudApp, jobs as handlers} from '../app.mts';
import {readPlatformConfig} from '../lib/config.mjs';

let handler;
export default async function main(ctx) {
  if (!handler) {
    // Test-only broker. No request from the fixture reaches a real identity service.
    const internalFetch=globalThis.fetch;
    globalThis.fetch=async(url,req)=>{
      if(url.startsWith('http://127.0.0.1:'+process.env.VXCLOUD_PREVIEW_PORT+'/'))return internalFetch(url,req);
      if(url!=='http://127.0.0.1:19887/internal/exchange')throw Error('Unexpected URL')
      const {code}=JSON.parse(req.body)
      return {ok:true,json:async()=>({credential:code,account:code.slice(0,24)})}
    }
    handler = createVxCloudApp(readPlatformConfig(process.env), {
      wechatRequest: async (url, options) => {
        const data = JSON.parse(options.body);
        const json = result => ({status:200,text:async()=>JSON.stringify(result)});
        if (url === 'https://api.weixin.qq.com/cgi-bin/stable_token' && data.appid === 'wx_alice_real'
            && data.secret === 'sec_alice_real') return json({access_token:'alice-token',expires_in:7200});
        if (url === 'https://api.weixin.qq.com/wxa/msg_sec_check?access_token=alice-token'
            && data.openid === 'e2e_openid_wx_alice_real_mp_code_1') return json({errcode:0,result:{suggest:'pass'}});
        if (url === 'https://api.weixin.qq.com/cgi-bin/message/subscribe/send?access_token=alice-token'
            && data.template_id === 'template') return json({errcode:0});
        if (url === 'https://api.weixin.qq.com/wxa/getwxacode?access_token=alice-token')
          return {status:200,arrayBuffer:async()=>Buffer.from('89504e470d0a1a0a','hex')};
        throw Error('Unexpected test OpenAPI request');
      },
      exchangeCode: async (code, appId) => ({
        openid: `e2e_openid_${appId}_${code}`,
        session_key: 'e2e_session_key',
        unionid: '',
      }),
    });
  }
  return await handler(ctx);
}

export const jobs = handlers;
export function app_startup(runtime) {
  runtime.schedule('vxcloud-tasks',1,'taskTick');
  runtime.schedule('vxcloud-backups',1,'backupTick');
}
