import {manageTasks,runTaskTick} from './lib/tasks.mjs';
import {cloudControl,cloudPhone} from './lib/cloud-preview.mjs';
import {previewGrant} from './lib/preview.mjs';
import {auditEnvironment,runBackupTick} from './lib/operations.mjs';
import {manageResource} from './lib/resources.mjs';
import fs from 'node:fs';
import path from 'node:path';
import {
  authenticateConsole, consoleBrowser, verifyConsoleWrite,
  createAccessToken,
  createInviteCode,
  listAccessTokens,
  vmanSession,
  requireAdminToken,
  revokeAccessToken,
} from './lib/auth.mjs';
import {
  consoleFunction,
  createEnv,
  createProject,
  listEnvVars,
  listEnvs,
  listProjects,
  listReleases,
  queryFunctionLogs,
  rollbackRelease,
  updateEnvWechatCredentials,
  upsertEnvVars,
} from './lib/control-plane.mjs';
import {VxCloudError, parseJsonBody, readPlatformConfig} from './lib/config.mjs';
import {ApplicationError} from './lib/cloud/runtime.mjs';
import {createRelayHandler} from './lib/relay-handler.mjs';
import {createTenantRuntime} from './lib/tenant-runtime.mjs';

const DATA_PLANE_RE = /^\/v1\/([a-zA-Z0-9][a-zA-Z0-9_-]{0,63})(\/.*)$/;

export function createVxCloudApp(config, options = {}) {
  const tenantRuntime = createTenantRuntime(config, options);
  const relayHandler = createRelayHandler(config, tenantRuntime);
  let consoleHtml;
  const staticAssetCache = new Map();
  const loadConsoleHtml = moduleRoot => {
    if (consoleHtml !== undefined) return consoleHtml;
    const htmlPath = path.join(moduleRoot || '.', 'console', 'index.html');
    consoleHtml = fs.existsSync(htmlPath) ? fs.readFileSync(htmlPath, 'utf8') : '<h1>vxcloud</h1>';
    return consoleHtml;
  };
  const loadConsoleAsset = (moduleRoot, fileName, contentType) => {
    const key = `${moduleRoot || '.'}:${fileName}`;
    if (staticAssetCache.has(key)) return staticAssetCache.get(key);
    const assetPath = path.join(moduleRoot || '.', 'console', fileName);
    if (!fs.existsSync(assetPath)) return null;
    const data = fs.readFileSync(assetPath);
    const entry = {
      status: 200,
      headers: {
        'content-type': contentType,
        'cache-control': 'public, max-age=86400',
        'x-content-type-options': 'nosniff',
      },
      bodyBase64: Buffer.from(data).toString('base64'),
    };
    staticAssetCache.set(key, entry);
    return entry;
  };

  return async function handle(ctx) {
    const requestId = ctx.runtime?.requestId || 'req';
    try {
      if (ctx.method === 'GET' && ctx.path === '/healthz') {
        return ctx.json({ok: true, service: 'vxcloud', version: '0.8.0-rc.2'}, 200);
      }

      // 1. Relay dynamic auth + Workbench Remote Relay Protocol v1
      if (ctx.path === '/relay/auth' || ctx.path === '/relay/auth/takeover' || ctx.path.startsWith('/workbench/remote/')) {
        const res = await relayHandler(ctx);
        if (res !== undefined) return res;
      }

      // 2. Multi-tenant Mini Program Data Plane: /v1/<env_id>/*
      const phone=/^\/preview\/([a-f0-9]{64})(\/.*)$/.exec(ctx.path);
      if(config.legacyPreview&&phone)return await cloudPhone(ctx,config,tenantRuntime,phone[1],phone[2]);
      const dpMatch = DATA_PLANE_RE.exec(ctx.path);
      if (dpMatch) {
        return await tenantRuntime.handleRequest(ctx, dpMatch[1], dpMatch[2]);
      }

      // 3. Console static UI & brand assets (logo + favicon)
      if (ctx.method === 'GET' && (ctx.path === '/' || ctx.path === '/console' || ctx.path === '/console/')) {
        ctx.setHeader?.('cache-control','no-store');
        ctx.header('content-type', 'text/html; charset=utf-8');
        return ctx.text(loadConsoleHtml(ctx.runtime?.moduleRoot), 200);
      }
      if (ctx.method === 'GET' && ['/alerts.mjs','/tasks.js','/studio-document.js', '/functions.js', '/resources.js', '/studio-grid.js'].includes(ctx.path)) {
        const asset = loadConsoleAsset(ctx.runtime?.moduleRoot, ctx.path.slice(1), 'text/javascript; charset=utf-8');
        if (asset) return asset;
      }
      if (ctx.method === 'GET' && ctx.path === '/logo.png') {
        const asset = loadConsoleAsset(ctx.runtime?.moduleRoot, 'logo.png', 'image/png');
        if (asset) return asset;
      }
      if (ctx.method === 'GET' && (ctx.path === '/favicon.ico')) {
        const asset = loadConsoleAsset(ctx.runtime?.moduleRoot, 'favicon.ico', 'image/x-icon');
        if (asset) return asset;
      }
      if (ctx.method === 'GET' && (ctx.path === '/favicon.png' || ctx.path === '/apple-touch-icon.png')) {
        const asset = loadConsoleAsset(ctx.runtime?.moduleRoot, 'favicon.png', 'image/png');
        if (asset) return asset;
      }

      // 4. Operator Admin API (create invite codes)
      if (ctx.method === 'POST' && ctx.path === '/api/admin/invites') {
        requireAdminToken(ctx, config);
        const body = parseJsonBody(ctx, 16384);
        const invite = await createInviteCode(ctx.runtime.db, body, config);
        return ctx.json({invite, requestId}, 201);
      }

      // 5. Developer Console API
      const consoleRequest=ctx.path.startsWith('/api/console/');
      if(consoleRequest)ctx.setHeader?.('cache-control','no-store');
      const browser=consoleRequest?consoleBrowser(ctx,config):null;
      const loginConfig=browser?.config||config;
      const reply=(session,status)=>ctx.json({...(browser?browser.reply(session):session),requestId},status);
      if(browser&&ctx.method==='POST'&&ctx.path==='/api/console/session'){
        if(!browser.token)return ctx.json({session:null},200);
        try{await authenticateConsole(ctx,ctx.runtime.db,config,browser)}
        catch(e){
          if(e.code==='UNAUTHORIZED')return ctx.json({session:null},200);
          throw e;
        }
        return ctx.json({session:browser.current},200);
      }
      if(browser&&ctx.method==='POST'&&ctx.path==='/api/console/logout'){
        await browser.logout(ctx.runtime.db);
        return ctx.json({ok:true},200);
      }
      if(ctx.method==='POST'&&ctx.path==='/api/console/vman'){
        const session=await vmanSession(ctx,ctx.runtime.db,loginConfig,parseJsonBody(ctx,4096),browser)
        return reply(session,200)
      }
      if (['/api/console/register','/api/console/login'].includes(ctx.path)) {
        return ctx.json({error:{code:'VMAN_REQUIRED'},requestId},410);
      }
      if (ctx.path.startsWith('/api/console/')) {
        const user = await authenticateConsole(ctx, ctx.runtime.db, config, browser);
        const db = ctx.runtime.db;
        if(ctx.method==='POST'&&['/api/console/tokens','/api/console/tokens/revoke','/api/console/envs','/api/console/envs/credentials'].includes(ctx.path)){
          await verifyConsoleWrite(ctx,db,user)
        }
        if(config.legacyPreview && ctx.method==='POST' && ctx.path==='/api/console/preview/cloud'){
          const body=parseJsonBody(ctx,2048);
          if(['generate','discard'].includes(body.action))await verifyConsoleWrite(ctx,db,user);
          return await cloudControl(ctx,config,user.userId,body);
        }
        if(config.legacyPreview && ctx.method==='POST' && ctx.path==='/api/console/preview/grant'){
          return ctx.json(await previewGrant(db,config,user.userId,parseJsonBody(ctx,2048)),200);
        }
        if(ctx.method==='POST' && ctx.path==='/api/console/tasks'){
          const body=parseJsonBody(ctx,32768);
          if(body.action!=='list') await verifyConsoleWrite(ctx,db,user);
          return ctx.json(await manageTasks(ctx,config,user.userId,'console',body),200);
        }
        const resource = /^\/api\/console\/resources\/(access|access-set|collections|documents|read|create|update|remove|files|upload|download|delete|import|export|fileImport|fileExport|backup|backups|preview|restore|discard|usage|health|audit|policy|policy-set)$/.exec(ctx.path);
        if (ctx.method === 'POST' && resource) {
          const action = resource[1];
          if (['create','update','remove','upload','delete','import','fileImport','backup','restore','discard','access-set','policy-set'].includes(action)) await verifyConsoleWrite(ctx,db,user);
          const limit = ['import','fileImport'].includes(action) ? 4 * 1024 * 1024
            : action === 'upload' ? Math.ceil(config.storageMaxFileBytes / 3) * 4 + 8192
            : ['create','update'].includes(action) ? config.documentLimitBytes + 8192 : 16384;
          const result = await manageResource(db, user.userId, action, parseJsonBody(ctx,limit), config, tenantRuntime, requestId);
          return ctx.json(result, 200);
        }
        const fnRoute = /^\/api\/console\/functions\/(list|read|publish|invoke)$/.exec(ctx.path);
        if (ctx.method === 'POST' && fnRoute) {
          const action = fnRoute[1];
          if (action === 'publish' || action === 'invoke') await verifyConsoleWrite(ctx, db, user);
          const body = parseJsonBody(ctx, config.bodyLimitBytes);
          const execute = () => consoleFunction(db, user.userId, action, body, config);
          const result = action === 'publish'
            ? await auditEnvironment(ctx,config,user.userId,'console',action,body,execute)
            : await execute();
          if (action === 'invoke') return await auditEnvironment(ctx,config,user.userId,'console',action,body,
            () => tenantRuntime.testFunction(ctx,body));
          if (action === 'publish') tenantRuntime.invalidateEnv(body.env_id);
          return ctx.json(result, 200);
        }
        if (ctx.method === 'GET' && ctx.path === '/api/console/me') {
          return ctx.json({user, relayURL: config.relayURL, publicBaseURL: config.publicBaseURL}, 200);
        }
        if (ctx.method === 'GET' && ctx.path === '/api/console/projects') {
          return ctx.json({projects: await listProjects(db, user, config)}, 200);
        }
        if (ctx.method === 'POST' && ctx.path === '/api/console/projects') {
          const project = await createProject(db, user, parseJsonBody(ctx, 16384), config);
          return ctx.json({project}, 201);
        }
        if (ctx.method === 'GET' && ctx.path === '/api/console/envs') {
          return ctx.json({environments: await listEnvs(db, user, config)}, 200);
        }
        if (ctx.method === 'POST' && ctx.path === '/api/console/envs') {
          const env = await createEnv(db, user, parseJsonBody(ctx, 16384), config);
          return ctx.json({environment: env}, 201);
        }
        if (ctx.method === 'POST' && ctx.path === '/api/console/envs/credentials') {
          const body = parseJsonBody(ctx, 16384);
          const updated = await auditEnvironment(ctx,config,user.userId,'console','credentials',{env_id:body.envId || body.env_id},
            () => updateEnvWechatCredentials(db, user.userId, body.envId || body.env_id, body, config));
          tenantRuntime.invalidateEnv(updated.env_id);
          return ctx.json({environment: updated}, 200);
        }
        if (ctx.method === 'GET' && ctx.path === '/api/console/tokens') {
          return ctx.json({tokens: await listAccessTokens(db, user, config)}, 200);
        }
        if (ctx.method === 'POST' && ctx.path === '/api/console/tokens') {
          const created = await createAccessToken(db, user, parseJsonBody(ctx, 16384), config);
          return ctx.json(created, 201);
        }
        if (ctx.method === 'POST' && ctx.path === '/api/console/tokens/revoke') {
          const body = parseJsonBody(ctx, 16384);
          return ctx.json(await revokeAccessToken(db, user, body.tokenId, config), 200);
        }
        if (ctx.method === 'POST' && ctx.path === '/api/console/vars/list') {
          const body = parseJsonBody(ctx, 16384);
          return ctx.json({variables: await listEnvVars(db, user.userId, body.env_id, config)}, 200);
        }
        if (ctx.method === 'POST' && ctx.path === '/api/console/vars/upsert') {
          const body = parseJsonBody(ctx, 65536);
          const result = await auditEnvironment(ctx,config,user.userId,'console','variables',body,
            () => upsertEnvVars(db, user.userId, body.env_id, body, config));
          tenantRuntime.invalidateEnv(body.env_id);
          return ctx.json(result, 200);
        }
        if (ctx.method === 'POST' && ctx.path === '/api/console/releases') {
          const body = parseJsonBody(ctx, 16384);
          return ctx.json({releases: await listReleases(db, user.userId, body.env_id, body.limit, config)}, 200);
        }
        if (ctx.method === 'POST' && ctx.path === '/api/console/rollback/preview') {
          return ctx.json(await rollbackRelease(db,user.userId,parseJsonBody(ctx,16384),config,true),200);
        }
        if (ctx.method === 'POST' && ctx.path === '/api/console/rollback') {
          await verifyConsoleWrite(ctx,db,user);
          const body = parseJsonBody(ctx, 16384);
          const result = await auditEnvironment(ctx,config,user.userId,'console','rollback',body,
            () => rollbackRelease(db, user.userId, body, config));
          tenantRuntime.invalidateEnv(body.env_id);
          return ctx.json(result, 200);
        }
        if (ctx.method === 'POST' && ctx.path === '/api/console/logs') {
          const body = parseJsonBody(ctx, 16384);
          return ctx.json({logs: await queryFunctionLogs(db, user.userId, body, config)}, 200);
        }
      }

      return ctx.json({error: {code: 'NOT_FOUND'}, requestId}, 404);
    } catch (error) {
      if (error instanceof VxCloudError) {
        return ctx.json({error: {code: error.code, message: error.message}, requestId}, error.status);
      }
      if (error instanceof ApplicationError) {
        return ctx.json({error: {code: error.code, message: error.message}, requestId}, error.status);
      }
      console.error('[vxcloud] internal error:', ctx.method, ctx.path, error?.stack || error);
      return ctx.json({error: {code: 'INTERNAL_ERROR'}, requestId}, 500);
    }
  };
}

let defaultHandler;
export default async function main(ctx) {
  if (!defaultHandler) {
    defaultHandler = createVxCloudApp(readPlatformConfig(process.env));
  }
  return await defaultHandler(ctx);
}


export function app_startup(runtime) {
  runtime.schedule('vxcloud-tasks',1,'taskTick');
  runtime.schedule('vxcloud-backups',30,'backupTick');
}

export const jobs = {
  async taskTick(runtime) {
    const config=readPlatformConfig(process.env);
    await runTaskTick(runtime,config,createTenantRuntime(config));
  },
  async backupTick(runtime) {
    const config = readPlatformConfig(process.env);
    await runBackupTick(runtime.db,config,createTenantRuntime(config));
  },
};
