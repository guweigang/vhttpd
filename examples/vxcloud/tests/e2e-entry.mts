import {createVxCloudApp} from '../app.mts';
import {readPlatformConfig} from '../lib/config.mjs';

let handler;
export default async function main(ctx) {
  if (!handler) {
    // Test-only broker. No request from the fixture reaches a real identity service.
    globalThis.fetch=async(url,req)=>{
      if(url!=='http://127.0.0.1:19887/internal/exchange')throw Error('Unexpected URL')
      const {code}=JSON.parse(req.body)
      return {ok:true,json:async()=>({credential:code,account:code.slice(0,24)})}
    }
    handler = createVxCloudApp(readPlatformConfig(process.env), {
      exchangeCode: async (code, appId) => ({
        openid: `e2e_openid_${appId}_${code}`,
        session_key: 'e2e_session_key',
        unionid: '',
      }),
    });
  }
  return await handler(ctx);
}
