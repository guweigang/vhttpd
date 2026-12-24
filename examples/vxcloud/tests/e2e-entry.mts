import {createVxCloudApp} from '../app.mts';
import {readPlatformConfig} from '../lib/config.mjs';

let handler;
export default async function main(ctx) {
  if (!handler) {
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
