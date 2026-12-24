import fs from 'node:fs';
import path from 'node:path';
import {randomUUID} from 'node:crypto';
import {sha256Hex} from './crypto.mjs';
import {VxCloudError, parseJsonBody} from './config.mjs';
import {loadRuntimeEnvRecord, recordFunctionLog} from './control-plane.mjs';
import {loadFunctions} from './cloud/loader.mjs';
import {createCloudInvoker, createStorageHttpBridge} from './cloud/runtime.mjs';
import {createStorageService} from './cloud/storage.mjs';

const FUNC_ROUTE_RE = /^\/functions\/([A-Za-z][A-Za-z0-9_-]{0,63})$/;

async function defaultExchangeWechatCode(code, appId, appSecret, signal) {
  const query = 'appid=' + encodeURIComponent(appId)
    + '&secret=' + encodeURIComponent(appSecret)
    + '&js_code=' + encodeURIComponent(code)
    + '&grant_type=authorization_code';
  try {
    const response = await fetch('https://api.weixin.qq.com/sns/jscode2session?' + query, {signal});
    if (response.status !== 200) throw new Error('exchange failed');
    const text = await response.text();
    if (text.length > 8192) throw new Error('oversize response');
    return JSON.parse(text);
  } catch (_) {
    throw new VxCloudError('WECHAT_UNAVAILABLE', 502);
  }
}

function bearerToken(ctx) {
  const value = ctx.headers?.authorization || ctx.headers?.Authorization;
  if (typeof value !== 'string' || !/^Bearer [a-f0-9]{64}$/.test(value)) {
    throw new VxCloudError('UNAUTHORIZED', 401);
  }
  return value.slice(7);
}

class LruCache {
  constructor(limit = 64) {
    this.limit = limit;
    this.map = new Map();
  }
  get(key) {
    if (!this.map.has(key)) return undefined;
    const val = this.map.get(key);
    this.map.delete(key);
    this.map.set(key, val);
    return val;
  }
  set(key, value) {
    if (this.map.has(key)) this.map.delete(key);
    this.map.set(key, value);
    while (this.map.size > this.limit) {
      const oldest = this.map.keys().next().value;
      this.map.delete(oldest);
    }
  }
  deletePrefix(prefix) {
    for (const key of Array.from(this.map.keys())) {
      if (key.startsWith(prefix)) this.map.delete(key);
    }
  }
}

export function createTenantRuntime(config, {exchangeCode = defaultExchangeWechatCode} = {}) {
  const releaseCache = new LruCache(config.releaseCacheSize);
  const storageCache = new LruCache(config.releaseCacheSize);

  function invalidateEnv(envId) {
    releaseCache.deletePrefix(envId + ':');
  }

  async function resolveEnv(db, envId) {
    const record = await loadRuntimeEnvRecord(db, envId, config);
    if (!record) throw new VxCloudError('ENV_NOT_FOUND', 404);
    return record;
  }

  function getEnvStorage(env) {
    let entry = storageCache.get(env.envId);
    if (entry) return entry;
    const root = path.join(config.storageRoot, env.envId);
    const service = createStorageService({
      root,
      publicBaseURL: `${config.publicBaseURL}/v1/${env.envId}`,
      maxFileBytes: config.storageMaxFileBytes,
      urlTTLSeconds: config.storageURLTTLSeconds,
    });
    const http = createStorageHttpBridge(service, env.envId, env.projectId, config);
    entry = Object.freeze({service, http});
    storageCache.set(env.envId, entry);
    return entry;
  }

  function getReleaseInvoker(env) {
    if (!env.activeReleaseId) {
      throw new VxCloudError('ENV_NOT_DEPLOYED', 404, 'Environment has no active release');
    }
    const cacheKey = `${env.envId}:${env.activeReleaseId}:${env.updatedMs || 0}`;
    let entry = releaseCache.get(cacheKey);
    if (entry) return entry;
    const releaseDir = path.join(config.releasesRoot, env.envId, env.activeReleaseId);
    if (!fs.existsSync(releaseDir)) {
      throw new VxCloudError('RELEASE_ARTIFACT_MISSING', 503);
    }
    const cfDir = path.join(releaseDir, 'cloudfunctions');
    const funcRoot = fs.existsSync(cfDir) && fs.statSync(cfDir).isDirectory() ? cfDir : releaseDir;
    const factories = loadFunctions(funcRoot, {environment: env.variables});
    const storageEntry = getEnvStorage(env);
    const invoke = createCloudInvoker(factories, env.envId, {storage: storageEntry.service});
    entry = Object.freeze({factories, invoke, storage: storageEntry});
    releaseCache.set(cacheKey, entry);
    return entry;
  }

  async function handleLogin(ctx, env) {
    if (!env.wxAppId || !env.wxAppSecret) {
      throw new VxCloudError('WECHAT_NOT_CONFIGURED', 503);
    }
    const body = parseJsonBody(ctx, config.bodyLimitBytes);
    if (typeof body.code !== 'string' || !body.code.trim() || body.code.length > 256) {
      throw new VxCloudError('INVALID_LOGIN_CODE', 400);
    }
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), config.loginTimeoutMs);
    let rejectTimeout;
    const timeout = new Promise((_, reject) => { rejectTimeout = reject; });
    const onAbort = () => rejectTimeout(new VxCloudError('WECHAT_UNAVAILABLE', 502));
    controller.signal.addEventListener('abort', onAbort, {once: true});
    let identity;
    try {
      identity = await Promise.race([
        exchangeCode(body.code, env.wxAppId, env.wxAppSecret, controller.signal),
        timeout,
      ]);
    } catch (err) {
      if (err instanceof VxCloudError) throw err;
      throw new VxCloudError('WECHAT_UNAVAILABLE', 502);
    } finally {
      clearTimeout(timer);
      controller.signal.removeEventListener('abort', onAbort);
    }
    if (!identity || (identity.errcode !== undefined && identity.errcode !== 0)
      || typeof identity.openid !== 'string' || !identity.openid || identity.openid.length > 128
      || typeof identity.session_key !== 'string' || !identity.session_key) {
      throw new VxCloudError('INVALID_LOGIN_CODE', 401);
    }
    const token = (randomUUID() + randomUUID()).replace(/-/g, '');
    const tokenHash = sha256Hex(`${env.envId}:${token}`);
    const userId = sha256Hex(`${env.projectId}:${env.envId}:${identity.openid}`);
    const expires = Date.now() + config.wechatSessionSeconds * 1000;
    await ctx.runtime.db.transaction(async db => {
      await db.execute(
        'INSERT INTO wcf_users (user_id, app_id, open_id, union_id, display_name) VALUES ($1,$2,$3,$4,$5) ON CONFLICT (user_id) DO NOTHING',
        [userId, env.projectId, identity.openid, identity.unionid || '', 'New user'],
        {timeoutMs: config.databaseTimeoutMs},
      );
      await db.execute(
        'INSERT INTO wcf_sessions (token_hash, app_id, user_id, open_id, union_id, expires_ms) VALUES ($1,$2,$3,$4,$5,$6)',
        [tokenHash, env.projectId, userId, identity.openid, identity.unionid || '', String(expires)],
        {timeoutMs: config.databaseTimeoutMs},
      );
    }, {timeoutMs: config.databaseTimeoutMs});
    return {token, expiresAt: expires};
  }

  async function authenticateMiniProgram(ctx, env) {
    const tokenHash = sha256Hex(`${env.envId}:${bearerToken(ctx)}`);
    const result = await ctx.runtime.db.query(
      'SELECT user_id, open_id, union_id FROM wcf_sessions WHERE token_hash = $1 AND app_id = $2 AND expires_ms > $3',
      [tokenHash, env.projectId, String(Date.now())],
      {timeoutMs: config.databaseTimeoutMs},
    );
    if (result.rows.length !== 1) throw new VxCloudError('UNAUTHORIZED', 401);
    const row = result.rows[0];
    return Object.freeze({
      APPID: env.wxAppId || env.projectId,
      PROJECT_ID: env.projectId,
      OPENID: row.open_id,
      UNIONID: row.union_id || '',
      userId: row.user_id,
    });
  }

  async function handleRequest(ctx, envId, subPath) {
    ctx.header('cache-control', 'no-store');
    const requestId = ctx.runtime.requestId;
    const env = await resolveEnv(ctx.runtime.db, envId);
    const storage = getEnvStorage(env);

    // Public signed download endpoint: GET /v1/<env_id>/storage/file/<fileId>
    // Do not use Object.create(ctx): VhttpdContext uses JS private fields (#runtime).
    const subCtx = {
      method: ctx.method,
      path: subPath,
      headers: ctx.headers,
      query: ctx.query,
      body: ctx.body,
      runtime: ctx.runtime,
      header: (...args) => ctx.header(...args),
      json: (...args) => ctx.json(...args),
      text: (...args) => ctx.text(...args),
    };
    const publicStorageResult = await storage.http.public(subCtx);
    if (publicStorageResult !== undefined) return publicStorageResult;

    if (ctx.method !== 'POST') throw new VxCloudError('METHOD_NOT_ALLOWED', 405);
    if (subPath === '/auth/login') {
      const session = await handleLogin(ctx, env);
      return ctx.json({...session, requestId}, 200);
    }
    if (subPath.startsWith('/storage/')) {
      const identity = await authenticateMiniProgram(ctx, env);
      const body = parseJsonBody(ctx, storage.http.bodyLimit);
      return await storage.http.authenticated(subCtx, body, identity);
    }

    const match = FUNC_ROUTE_RE.exec(subPath);
    if (!match) throw new VxCloudError('FUNCTION_NOT_FOUND', 404);
    const functionName = match[1];
    const identity = await authenticateMiniProgram(ctx, env);
    const event = parseJsonBody(ctx, config.bodyLimitBytes);

    // Authenticated remote-to-local takeover (isolated by env_id + OPENID + carrier_id).
    if (typeof ctx.runtime.takeover === 'function') {
      let forwarded;
      try {
        forwarded = ctx.runtime.takeover({
          app_id: env.envId,
          account: identity.OPENID,
          method: ctx.method,
          path: subPath,
          body: JSON.stringify(event),
          headers: {authorization: ctx.headers?.authorization || ''},
        });
      } catch (_) {
        throw new VxCloudError('DEBUG_RESULT_UNKNOWN', 502);
      }
      if (forwarded?.handled) {
        for (const [k, v] of Object.entries(forwarded.headers || {})) ctx.header(k, v);
        return ctx.text(forwarded.body, forwarded.status);
      }
    }

    const release = getReleaseInvoker(env);
    if (!Object.prototype.hasOwnProperty.call(release.factories, functionName)) {
      throw new VxCloudError('FUNCTION_NOT_FOUND', 404);
    }
    const invokeConfig = Object.freeze({
      driver: config.driver,
      functionTimeoutMs: config.functionTimeoutMs,
      databaseTimeoutMs: config.databaseTimeoutMs,
      bodyLimitBytes: config.bodyLimitBytes,
      documentLimitBytes: config.documentLimitBytes,
      resultLimitBytes: config.resultLimitBytes,
      partitionAppId: env.projectId,
    });
    const started = Date.now();
    try {
      const result = await release.invoke(functionName, event, identity, ctx.runtime, invokeConfig);
      await recordFunctionLog(ctx.runtime.db, {
        envId: env.envId,
        functionName,
        requestId,
        openId: identity.OPENID,
        status: 200,
        durationMs: Date.now() - started,
      }, config);
      return ctx.json({result: result === undefined ? null : result, requestId}, 200);
    } catch (error) {
      const status = error?.status || 500;
      const code = error?.code || 'FUNCTION_FAILED';
      await recordFunctionLog(ctx.runtime.db, {
        envId: env.envId,
        functionName,
        requestId,
        openId: identity.OPENID,
        status,
        durationMs: Date.now() - started,
        errorCode: code,
        message: String(error?.message || code),
      }, config);
      throw new VxCloudError(code, status);
    }
  }

  return Object.freeze({handleRequest, invalidateEnv});
}
