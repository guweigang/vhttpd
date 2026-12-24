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
        capabilities: ['envs', 'deploy', 'rollback', 'vars', 'logs', 'takeover'],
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
      const status = await commitDeployment(db, principal.userId, body, config);
      tenantRuntime.invalidateEnv(status.env_id);
      return ctx.json(status, 200);
    }

    if (ctx.path === '/workbench/remote/releases.list') {
      requireScope(principal, 'deploy');
      const body = parseJsonBody(ctx, 16384);
      const releases = await listReleases(db, principal.userId, body.env_id, body.limit, config);
      return ctx.json({releases}, 200);
    }

    if (ctx.path === '/workbench/remote/deploy.rollback') {
      requireScope(principal, 'rollback');
      const body = parseJsonBody(ctx, 16384);
      const status = await rollbackRelease(db, principal.userId, body, config);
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
      const result = await upsertEnvVars(db, principal.userId, body.env_id, body, config);
      tenantRuntime.invalidateEnv(body.env_id);
      return ctx.json(result, 200);
    }

    if (ctx.path === '/workbench/remote/logs.query') {
      requireScope(principal, 'logs');
      const body = parseJsonBody(ctx, 16384);
      const logs = await queryFunctionLogs(db, principal.userId, body, config);
      return ctx.json({logs}, 200);
    }

    throw new VxCloudError('ROUTE_NOT_FOUND', 404);
  };
}
