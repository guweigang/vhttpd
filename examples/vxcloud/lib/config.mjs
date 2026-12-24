import path from 'node:path';
import {deriveMasterKey} from './crypto.mjs';

export class VxCloudError extends Error {
  constructor(code, status = 400, message = '') {
    super(message || code);
    this.name = 'VxCloudError';
    this.code = code;
    this.status = status;
  }
}

function intEnv(env, key, fallback, min, max) {
  const raw = env[key];
  const value = raw === undefined || raw === '' ? fallback : Number(raw);
  if (!Number.isSafeInteger(value) || value < min || value > max) {
    throw new Error(`Invalid integer configuration for ${key}`);
  }
  return value;
}

export function readPlatformConfig(env = process.env) {
  const dataRoot = path.resolve(env.VXCLOUD_DATA_ROOT || './.runtime/vxcloud-data');
  const publicBaseURL = String(env.VXCLOUD_PUBLIC_BASE_URL || 'http://127.0.0.1:19890').replace(/\/$/, '');
  const relayURL = String(env.VXCLOUD_RELAY_URL || publicBaseURL.replace(/^http/i, 'ws') + '/relay').replace(/\/$/, '');
  const masterKey = deriveMasterKey(env.VXCLOUD_MASTER_KEY || '');
  return Object.freeze({
    masterKey,
    dataRoot,
    releasesRoot: path.join(dataRoot, 'releases'),
    stagingRoot: path.join(dataRoot, 'staging'),
    storageRoot: path.join(dataRoot, 'storage'),
    publicBaseURL,
    relayURL,
    adminToken: String(env.VXCLOUD_ADMIN_TOKEN || '').trim(),
    requireInvite: String(env.VXCLOUD_REQUIRE_INVITE || 'true').toLowerCase() !== 'false',
    driver: 'pgsql',
    consoleSessionSeconds: intEnv(env, 'VXCLOUD_CONSOLE_SESSION_SECONDS', 86400 * 7, 300, 86400 * 30),
    wechatSessionSeconds: intEnv(env, 'VXCLOUD_WECHAT_SESSION_SECONDS', 3600, 60, 86400),
    functionTimeoutMs: intEnv(env, 'VXCLOUD_FUNCTION_TIMEOUT_MS', 3000, 50, 60000),
    databaseTimeoutMs: intEnv(env, 'VXCLOUD_DATABASE_TIMEOUT_MS', 30000, 1000, 120000),
    loginTimeoutMs: intEnv(env, 'VXCLOUD_LOGIN_TIMEOUT_MS', 5000, 100, 30000),
    bodyLimitBytes: intEnv(env, 'VXCLOUD_BODY_LIMIT_BYTES', 262144, 1024, 16777216),
    documentLimitBytes: intEnv(env, 'VXCLOUD_DOCUMENT_LIMIT_BYTES', 1048576, 1024, 16777216),
    resultLimitBytes: intEnv(env, 'VXCLOUD_RESULT_LIMIT_BYTES', 1048576, 1024, 16777216),
    storageMaxFileBytes: intEnv(env, 'VXCLOUD_STORAGE_MAX_FILE_BYTES', 10485760, 1024, 67108864),
    storageURLTTLSeconds: intEnv(env, 'VXCLOUD_STORAGE_URL_TTL_SECONDS', 600, 1, 3600),
    maxBundleBytes: intEnv(env, 'VXCLOUD_MAX_BUNDLE_BYTES', 16 * 1024 * 1024, 65536, 64 * 1024 * 1024),
    maxBundleFiles: intEnv(env, 'VXCLOUD_MAX_BUNDLE_FILES', 512, 1, 4096),
    releaseCacheSize: intEnv(env, 'VXCLOUD_RELEASE_CACHE_SIZE', 64, 4, 512),
    envCacheTtlMs: intEnv(env, 'VXCLOUD_ENV_CACHE_TTL_MS', 5000, 100, 60000),
    passwordIterations: intEnv(env, 'VXCLOUD_PASSWORD_ITERATIONS', 10000, 1000, 100000),
  });
}

export function parseJsonBody(ctx, limitBytes = 262144) {
  const text = ctx.bodyText('');
  if (typeof text !== 'string' || Buffer.byteLength(text, 'utf8') > limitBytes) {
    throw new VxCloudError('BODY_TOO_LARGE', 413);
  }
  if (!text.trim()) return {};
  let parsed;
  try {
    parsed = JSON.parse(text);
  } catch (_) {
    throw new VxCloudError('INVALID_JSON', 400);
  }
  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
    throw new VxCloudError('INVALID_BODY', 400);
  }
  return parsed;
}

export function extractBearer(ctx) {
  const raw = ctx.headers?.authorization || ctx.headers?.Authorization || '';
  if (typeof raw !== 'string') return '';
  const trimmed = raw.trim();
  if (trimmed.length > 7 && trimmed.slice(0, 7).toLowerCase() === 'bearer ') {
    return trimmed.slice(7).trim();
  }
  return '';
}

export function assertIdentifier(value, label, pattern = /^[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}$/) {
  if (typeof value !== 'string' || !pattern.test(value)) {
    throw new VxCloudError('INVALID_PARAM', 400, `Invalid ${label}`);
  }
  return value;
}
