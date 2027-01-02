// A phone request blocks a vjsx lane while takeover waits for the CLI.
// Resource calls must not queue behind the requests that are waiting for them.
// Do not re-export app_startup or register another backup scheduler.
import {createVxCloudApp} from './app.mts';
import {readPlatformConfig} from './lib/config.mjs';

let handler;
export default async function debug(ctx) {
  if (ctx.method === "GET" && ctx.path === "/healthz/debug") return ctx.json({ok:true,service:"vxcloud-debug"},200);
  if (ctx.path !== '/workbench/remote/debug.resource') return ctx.json({error:{code:'NOT_FOUND'}},404);
  if (!handler) handler = createVxCloudApp(readPlatformConfig(process.env));
  return handler(ctx);
}
