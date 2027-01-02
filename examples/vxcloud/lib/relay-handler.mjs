import {health} from './monitoring.mjs';
import {manageTasks} from './tasks.mjs';
import {cloudControl} from './cloud-preview.mjs';
import {previewGrant} from './preview.mjs';
import {debugResource} from './debug-resources.mjs';
import {auditEnvironment} from './operations.mjs';
import {verifyAccessToken} from './auth.mjs';
import {
  commitDeployment,
  listEnvVars,
  listEnvs,
  listReleases,
  prepareDeployment,
  queryFunctionLogs,
  requireOwnedEnv,
  rollbackRelease,
  upsertEnvVars,
} from './control-plane.mjs';
import {VxCloudError, parseJsonBody} from './config.mjs';

function requireRelayPrincipal(ctx) {
  if (ctx.headers?.['x-vhttpd-relay-internal'] !== '1') {
    throw new VxCloudError('RELAY_INTERNAL_ONLY', 403);
  }
  const principalId = String(ctx.headers?.['x-vhttpd-relay-principal'] || '').trim();
  if (!principalId) throw new VxCloudError('UNAUTHORIZED', 401);
  const scopes = String(ctx.headers?.['x-vhttpd-relay-scopes'] || '')
    .split(',')
    .map(s => s.trim())
    .filter(Boolean);
  return {userId: principalId, scopes: new Set(scopes)};
}

function requireScope(principal, scope) {
  if (principal.scopes.size > 0 && !principal.scopes.has(scope) && !principal.scopes.has('*')) {
    throw new VxCloudError('INSUFFICIENT_SCOPE', 403, `Missing scope: ${scope}`);
  }
}

export function createRelayHandler(config, tenantRuntime) {
  return async function handleRelay(ctx) {
    // 1. Dynamic handshake authentication callback from vhttpd Relay Hub.
    if (ctx.path === '/relay/auth') {
      if (ctx.headers?.['x-vhttpd-relay-internal'] !== '1') {
        return ctx.json({ok: false, error: 'forbidden'}, 403);
      }
      const body = parseJsonBody(ctx, 16384);
      const verified = await verifyAccessToken(ctx.runtime.db, body.token, config);
      if (!verified) {
        return ctx.json({ok: false, error: 'unauthorized'}, 401);
      }
      return ctx.json({
        ok: true,
        principal_id: verified.principalId,
        scopes: verified.scopes,
        metadata: {
          email: verified.email,
          display_name: verified.displayName,
          token_id: verified.tokenId,
        },
      }, 200);
    }

    // 2. Takeover authorization callback from vhttpd debug-control.
    if (ctx.path === '/relay/auth/takeover') {
      const principal = requireRelayPrincipal(ctx);
      requireScope(principal, 'takeover');
      const body = parseJsonBody(ctx, 16384);
      try {
        await requireOwnedEnv(ctx.runtime.db, principal.userId, String(body.app_id || ''), config);
        return ctx.json({ok: true}, 200);
      } catch (_) {
        return ctx.json({ok: false, error: 'takeover_forbidden'}, 403);
      }
    }

    // 3. Standard Workbench Remote Relay Protocol v1 routes.
    if (!ctx.path.startsWith('/workbench/remote/')) return undefined;
    const principal = requireRelayPrincipal(ctx);
    const db = ctx.runtime.db;

    if(ctx.path==='/workbench/remote/tasks'){
      if(!principal.scopes.has('tasks'))throw new VxCloudError('INSUFFICIENT_SCOPE',403);
      return ctx.json(await manageTasks(ctx,config,principal.userId,'relay',parseJsonBody(ctx,32768)),200);
    }
    if (config.legacyPreview && ctx.path === '/workbench/remote/preview.source') {
      requireScope(principal,'deploy');
      return await cloudControl(ctx,config,principal.userId,parseJsonBody(ctx,560000),'relay');
    }
    if (config.legacyPreview && ctx.path === '/workbench/remote/preview.verify') {
      for(const scope of ['envs','logs','takeover'])requireScope(principal,scope);
      return ctx.json(await previewGrant(db,config,principal.userId,parseJsonBody(ctx,2048),true),200);
    }
    if (ctx.path === '/workbench/remote/debug.resource') {
      requireScope(principal,'takeover');
      return debugResource(ctx,config,tenantRuntime,principal.userId,parseJsonBody(ctx,1048576));
    }

    if (ctx.path === '/workbench/remote/capabilities') {
      const userRes = await db.query(
        'SELECT user_id, email, display_name FROM wcp_users WHERE user_id = $1',
        [principal.userId],
        {timeoutMs: config.databaseTimeoutMs},
      );
      const u = userRes.rows[0] || {user_id: principal.userId, email: '', display_name: ''};
      return ctx.json({
        protocol_version: 1,
        mode: 'managed_env',
        deploy_kind: 'directory_bundle',
        provider_name: 'vxcloud',
        principal: {
          id: u.user_id,
          email: u.email,
          name: u.display_name,
        },
        capabilities: [...(principal.scopes.has('tasks')?['tasks']:[]),'envs', 'deploy', 'rollback', 'rollback.preview', 'vars', 'logs', 'takeover', 'debug.resource', 'debug.transaction', 'debug.transfer', ...(config.legacyPreview?['preview.verify']:[]),...(config.previewToken?['preview.source']:[])],
        limits: {
          max_bundle_bytes: config.maxBundleBytes,
          max_bundle_files: config.maxBundleFiles,
        },
      }, 200);
    }

    if (ctx.path === '/workbench/remote/envs.list') {
      requireScope(principal, 'envs');
      const environments = await listEnvs(db, principal, config);
      return ctx.json({environments}, 200);
    }

    if (ctx.path === '/workbench/remote/deploy.prepare') {
      requireScope(principal, 'deploy');
      const body = parseJsonBody(ctx, config.maxBundleBytes * 2);
      const preview = await prepareDeployment(db, principal.userId, body, config);
      return ctx.json(preview, 200);
    }

    if (ctx.path === '/workbench/remote/deploy.commit') {
      requireScope(principal, 'deploy');
      const body = parseJsonBody(ctx, 65536);
      const status = await auditEnvironment(ctx,config,principal.userId,'relay','deploy',body,
        () => commitDeployment(db, principal.userId, body, config));
      tenantRuntime.invalidateEnv(status.env_id);
      return ctx.json(status, 200);
    }

    if (ctx.path === '/workbench/remote/releases.list') {
      requireScope(principal, 'deploy');
      const body = parseJsonBody(ctx, 16384);
      const releases = await listReleases(db, principal.userId, body.env_id, body.limit, config);
      return ctx.json({releases}, 200);
    }

    if (ctx.path === '/workbench/remote/deploy.rollback.preview') {
      requireScope(principal,'rollback');
      return ctx.json(await rollbackRelease(db,principal.userId,parseJsonBody(ctx,16384),config,true),200);
    }
    if (ctx.path === '/workbench/remote/deploy.rollback') {
      requireScope(principal, 'rollback');
      const body = parseJsonBody(ctx, 16384);
      const status = await auditEnvironment(ctx,config,principal.userId,'relay','rollback',body,
        () => rollbackRelease(db, principal.userId, body, config));
      tenantRuntime.invalidateEnv(status.env_id);
      return ctx.json(status, 200);
    }

    if (ctx.path === '/workbench/remote/vars.list') {
      requireScope(principal, 'vars');
      const body = parseJsonBody(ctx, 16384);
      const variables = await listEnvVars(db, principal.userId, body.env_id, config);
      return ctx.json({variables}, 200);
    }

    if (ctx.path === '/workbench/remote/vars.upsert') {
      requireScope(principal, 'vars');
      const body = parseJsonBody(ctx, 262144);
      const result = await auditEnvironment(ctx,config,principal.userId,'relay','variables',body,
        () => upsertEnvVars(db, principal.userId, body.env_id, body, config));
      tenantRuntime.invalidateEnv(body.env_id);
      return ctx.json(result, 200);
    }

    if (ctx.path === '/workbench/remote/logs.query') {
      requireScope(principal, 'logs');
      const body = parseJsonBody(ctx, 16384);
      if(body.health===true) {
        const env=await requireOwnedEnv(db,principal.userId,body.env_id,config);
        return ctx.json({health:await health(db,env,config)},200);
      }
      const logs = await queryFunctionLogs(db, principal.userId, body, config);
      return ctx.json({logs}, 200);
    }

    throw new VxCloudError('ROUTE_NOT_FOUND', 404);
  };
}
