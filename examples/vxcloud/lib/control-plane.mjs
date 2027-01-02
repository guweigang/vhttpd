import {insertWithRetry, serializationAbort} from './cloud/serialization.mjs';
import fs from 'node:fs';
import path from 'node:path';
import {decryptSecret, encryptSecret, randomHex, sha256Hex} from './crypto.mjs';
import {VxCloudError, assertIdentifier} from './config.mjs';

const FORBIDDEN_SEGMENTS = new Set(['.git', '.env', '.runtime', 'node_modules', '.ok', '.desktop-deployments']);
const FORBIDDEN_FILES = new Set(['.env', '.env.local', '.env.production', 'id_rsa', 'id_ed25519', '.signing-key']);
const FUNC_NAME_RE = /^[A-Za-z][A-Za-z0-9_-]{0,63}$/;
const VAR_KEY_RE = /^[A-Za-z_][A-Za-z0-9_]{0,127}$/;

function ensureDir(dir) {
  fs.mkdirSync(dir, {recursive: true, mode: 0o700});
}

function normalizeBundlePath(raw) {
  if (typeof raw !== 'string') throw new VxCloudError('INVALID_BUNDLE_PATH', 400);
  const cleaned = raw.replace(/\\/g, '/').replace(/^\/+/, '');
  if (!cleaned || cleaned.length > 512 || /[\u0000-\u001f\u007f]/.test(cleaned)) {
    throw new VxCloudError('INVALID_BUNDLE_PATH', 400);
  }
  const parts = cleaned.split('/');
  for (const part of parts) {
    if (!part || part === '.' || part === '..') throw new VxCloudError('INVALID_BUNDLE_PATH', 400);
    if (FORBIDDEN_SEGMENTS.has(part)) throw new VxCloudError('FORBIDDEN_BUNDLE_PATH', 400, `Forbidden path segment: ${part}`);
  }
  const base = parts[parts.length - 1];
  if (FORBIDDEN_FILES.has(base) || base.endsWith('.pem') || base.endsWith('.key')) {
    throw new VxCloudError('FORBIDDEN_BUNDLE_PATH', 400, `Sensitive file not allowed in bundle: ${base}`);
  }
  return parts.join('/');
}

function parseJsonColumn(raw, fallback = {}) {
  if (raw && typeof raw === 'object') return raw;
  if (typeof raw === 'string' && raw.trim()) {
    try { return JSON.parse(raw); } catch (_) {}
  }
  return fallback;
}

export async function createProject(db, user, {name, description = ''}, config) {
  const cleanName = String(name || '').trim();
  if (!cleanName || cleanName.length > 128) throw new VxCloudError('INVALID_PROJECT_NAME', 400);
  const projectId = 'prj_' + randomHex(10);
  const now = Date.now();
  await db.execute(
    'INSERT INTO wcp_projects (project_id, owner_user_id, name, description, created_ms) VALUES ($1,$2,$3,$4,$5)',
    [projectId, user.userId, cleanName, String(description || '').slice(0, 512), String(now)],
    {timeoutMs: config.databaseTimeoutMs},
  );
  return {projectId, name: cleanName, description: String(description || ''), createdAt: now};
}

export async function listProjects(db, user, config) {
  const res = await db.query(
    'SELECT project_id, name, description, created_ms FROM wcp_projects WHERE owner_user_id = $1 ORDER BY created_ms DESC',
    [user.userId],
    {timeoutMs: config.databaseTimeoutMs},
  );
  return res.rows.map(r => ({
    projectId: r.project_id,
    name: r.name,
    description: r.description,
    createdAt: Number(r.created_ms || 0),
  }));
}

export async function createEnv(db, user, {projectId, name = 'prod', wxAppId = '', wxAppSecret = ''}, config) {
  assertIdentifier(projectId, 'projectId');
  const envName = assertIdentifier(String(name || 'prod').trim(), 'env name', /^[a-z0-9][a-z0-9_-]{0,31}$/);
  const prj = await db.query(
    'SELECT project_id, name FROM wcp_projects WHERE project_id = $1 AND owner_user_id = $2',
    [projectId, user.userId],
    {timeoutMs: config.databaseTimeoutMs},
  );
  if (prj.rows.length !== 1) throw new VxCloudError('PROJECT_NOT_FOUND', 404);
  const envId = 'env_' + randomHex(10);
  const now = Date.now();
  const cleanAppId = String(wxAppId || '').trim().slice(0, 128);
  const secretEnc = wxAppSecret ? encryptSecret(String(wxAppSecret).trim(), config.masterKey, `env:${envId}:wx_secret`) : '';
  try {
    await db.execute(
      `INSERT INTO wcp_envs (env_id, project_id, name, wx_app_id, wx_app_secret_enc, active_release_id, status, config_json, created_ms, updated_ms)
       VALUES ($1,$2,$3,$4,$5,'','active','{}'::jsonb,$6,$7)`,
      [envId, projectId, envName, cleanAppId, secretEnc, String(now), String(now)],
      {timeoutMs: config.databaseTimeoutMs},
    );
  } catch (err) {
    if (String(err?.message || '').toLowerCase().includes('unique')) {
      throw new VxCloudError('ENV_NAME_EXISTS', 409);
    }
    throw err;
  }
  return {
    envId,
    projectId,
    projectName: prj.rows[0].name,
    envName,
    wxAppId: cleanAppId,
    wxSecretConfigured: Boolean(secretEnc),
    activeReleaseId: '',
    publicBaseURL: `${config.publicBaseURL}/v1/${envId}`,
    status: 'active',
    createdAt: now,
    updatedAt: now,
  };
}

export async function listEnvs(db, user, config) {
  const res = await db.query(
    `SELECT e.env_id, e.project_id, p.name AS project_name, e.name AS env_name,
            e.wx_app_id, e.wx_app_secret_enc, e.active_release_id, e.status, e.created_ms, e.updated_ms
     FROM wcp_envs e
     JOIN wcp_projects p ON p.project_id = e.project_id
     WHERE p.owner_user_id = $1
     ORDER BY e.created_ms DESC`,
    [user.userId],
    {timeoutMs: config.databaseTimeoutMs},
  );
  return res.rows.map(r => ({
    env_id: r.env_id,
    project_id: r.project_id,
    project_name: r.project_name,
    env_name: r.env_name,
    wx_app_id: r.wx_app_id || '',
    wx_secret_configured: Boolean(r.wx_app_secret_enc),
    active_release_id: r.active_release_id || '',
    public_base_url: `${config.publicBaseURL}/v1/${r.env_id}`,
    status: r.status || 'active',
    created_at: Number(r.created_ms || 0),
    updated_at: Number(r.updated_ms || 0),
  }));
}

export async function requireOwnedEnv(db, userId, envId, config) {
  assertIdentifier(envId, 'env_id');
  const res = await db.query(
    `SELECT e.env_id, e.project_id, p.name AS project_name, p.owner_user_id, e.name AS env_name,
            e.wx_app_id, e.wx_app_secret_enc, e.active_release_id, e.status, e.config_json, e.updated_ms
     FROM wcp_envs e
     JOIN wcp_projects p ON p.project_id = e.project_id
     WHERE e.env_id = $1 AND p.owner_user_id = $2`,
    [envId, userId],
    {timeoutMs: config.databaseTimeoutMs},
  );
  if (res.rows.length !== 1) throw new VxCloudError('ENV_NOT_FOUND', 404);
  return res.rows[0];
}

export async function updateEnvWechatCredentials(db, userId, envId, {wxAppId, wxAppSecret}, config) {
  const env = await requireOwnedEnv(db, userId, envId, config);
  const nextAppId = wxAppId !== undefined ? String(wxAppId).trim().slice(0, 128) : (env.wx_app_id || '');
  const nextSecretEnc = wxAppSecret !== undefined && String(wxAppSecret).trim() !== ''
    ? encryptSecret(String(wxAppSecret).trim(), config.masterKey, `env:${envId}:wx_secret`)
    : (env.wx_app_secret_enc || '');
  const now = Date.now();
  await db.execute(
    'UPDATE wcp_envs SET wx_app_id = $1, wx_app_secret_enc = $2, updated_ms = $3 WHERE env_id = $4',
    [nextAppId, nextSecretEnc, String(now), envId],
    {timeoutMs: config.databaseTimeoutMs},
  );
  return {env_id: envId, wx_app_id: nextAppId, wx_secret_configured: Boolean(nextSecretEnc), updated_at: now};
}

export async function listEnvVars(db, userId, envId, config) {
  const env = await requireOwnedEnv(db, userId, envId, config);
  const res = await db.query(
    'SELECT var_key, value_enc, is_secret, updated_ms FROM wcp_env_vars WHERE env_id = $1 ORDER BY var_key ASC',
    [envId],
    {timeoutMs: config.databaseTimeoutMs},
  );
  const items = [
    {
      key: 'WECHAT_APP_ID',
      value_preview: env.wx_app_id || '',
      is_secret: false,
      configured: Boolean(env.wx_app_id),
      system: true,
      updated_at: Number(env.updated_ms || 0),
    },
    {
      key: 'WECHAT_APP_SECRET',
      value_preview: env.wx_app_secret_enc ? '********' : '',
      is_secret: true,
      configured: Boolean(env.wx_app_secret_enc),
      system: true,
      updated_at: Number(env.updated_ms || 0),
    },
  ];
  for (const row of res.rows) {
    const isSecret = row.is_secret === true || row.is_secret === 't' || row.is_secret === 'true';
    const plain = isSecret ? '' : decryptSecret(row.value_enc, config.masterKey, `env:${envId}:var:${row.var_key}`);
    items.push({
      key: row.var_key,
      value_preview: isSecret ? '********' : plain,
      is_secret: isSecret,
      configured: true,
      system: false,
      updated_at: Number(row.updated_ms || 0),
    });
  }
  return items;
}

export async function upsertEnvVars(db, userId, envId, {set = [], remove = []}, config) {
  await requireOwnedEnv(db, userId, envId, config);
  const now = Date.now();
  let wxAppId;
  let wxAppSecret;
  const customSet = [];
  for (const item of Array.isArray(set) ? set : []) {
    const key = String(item?.key || '').trim();
    if (!VAR_KEY_RE.test(key)) throw new VxCloudError('INVALID_VAR_KEY', 400, `Invalid variable key: ${key}`);
    const val = String(item?.value ?? '');
    if (Buffer.byteLength(val, 'utf8') > 16384) throw new VxCloudError('VAR_VALUE_TOO_LARGE', 400);
    if (key === 'WECHAT_APP_ID') { wxAppId = val; continue; }
    if (key === 'WECHAT_APP_SECRET') { wxAppSecret = val; continue; }
    customSet.push({key, value: val, isSecret: Boolean(item?.is_secret)});
  }
  if (wxAppId !== undefined || wxAppSecret !== undefined) {
    await updateEnvWechatCredentials(db, userId, envId, {wxAppId, wxAppSecret}, config);
  }
  const removeKeys = (Array.isArray(remove) ? remove : []).map(k => String(k || '').trim()).filter(k => k && k !== 'WECHAT_APP_ID' && k !== 'WECHAT_APP_SECRET');
  if (customSet.length > 0 || removeKeys.length > 0) {
    await db.transaction(async tx => {
      for (const entry of customSet) {
        const enc = encryptSecret(entry.value, config.masterKey, `env:${envId}:var:${entry.key}`);
        await tx.execute(
          `INSERT INTO wcp_env_vars (env_id, var_key, value_enc, is_secret, updated_ms)
           VALUES ($1,$2,$3,$4,$5)
           ON CONFLICT (env_id, var_key) DO UPDATE SET value_enc = EXCLUDED.value_enc, is_secret = EXCLUDED.is_secret, updated_ms = EXCLUDED.updated_ms`,
          [envId, entry.key, enc, entry.isSecret ? 'true' : 'false', String(now)],
          {timeoutMs: config.databaseTimeoutMs},
        );
      }
      for (const key of removeKeys) {
        await tx.execute('DELETE FROM wcp_env_vars WHERE env_id = $1 AND var_key = $2', [envId, key], {timeoutMs: config.databaseTimeoutMs});
      }
      await tx.execute('UPDATE wcp_envs SET updated_ms = $1 WHERE env_id = $2', [String(now), envId], {timeoutMs: config.databaseTimeoutMs});
    }, {timeoutMs: config.databaseTimeoutMs});
  }
  return {ok: true, env_id: envId, updated_at: now};
}

export async function loadRuntimeEnvRecord(db, envId, config) {
  assertIdentifier(envId, 'env_id');
  const res = await db.query(
    `SELECT e.env_id, e.project_id, e.name AS env_name, e.wx_app_id, e.wx_app_secret_enc,
            e.active_release_id, e.status, e.config_json, e.updated_ms
     FROM wcp_envs e
     WHERE e.env_id = $1`,
    [envId],
    {timeoutMs: config.databaseTimeoutMs},
  );
  if (res.rows.length !== 1) return null;
  const row = res.rows[0];
  if (row.status !== 'active') return null;
  const varsRes = await db.query(
    'SELECT var_key, value_enc FROM wcp_env_vars WHERE env_id = $1',
    [envId],
    {timeoutMs: config.databaseTimeoutMs},
  );
  const variables = {};
  for (const v of varsRes.rows) {
    variables[v.var_key] = decryptSecret(v.value_enc, config.masterKey, `env:${envId}:var:${v.var_key}`);
  }
  const wxAppSecret = row.wx_app_secret_enc
    ? decryptSecret(row.wx_app_secret_enc, config.masterKey, `env:${envId}:wx_secret`)
    : '';
  return Object.freeze({
    envId: row.env_id,
    projectId: row.project_id,
    envName: row.env_name,
    wxAppId: row.wx_app_id || '',
    wxAppSecret,
    activeReleaseId: row.active_release_id || '',
    updatedMs: Number(row.updated_ms || 0),
    configJson: parseJsonColumn(row.config_json, {}),
    variables: Object.freeze(variables),
  });
}

function detectFunctionsFromPaths(paths) {
  const hasCloudfunctionsPrefix = paths.some(p => p.startsWith('cloudfunctions/'));
  const functions = new Set();
  for (const p of paths) {
    if (hasCloudfunctionsPrefix) {
      const m = /^cloudfunctions\/([^/]+)\/index\.js$/.exec(p);
      if (m && FUNC_NAME_RE.test(m[1])) functions.add(m[1]);
    } else {
      const m = /^([^/]+)\/index\.js$/.exec(p);
      if (m && FUNC_NAME_RE.test(m[1])) functions.add(m[1]);
    }
  }
  return {
    functions: Array.from(functions).sort(),
    functionsRoot: hasCloudfunctionsPrefix ? 'cloudfunctions' : '.',
  };
}

export async function prepareDeployment(db, userId, {env_id: envId, files = [], source_fingerprint: fingerprint = ''}, config) {
  const env = await requireOwnedEnv(db, userId, envId, config);
  if (!Array.isArray(files) || files.length === 0) {
    throw new VxCloudError('EMPTY_BUNDLE', 400, 'Deployment bundle must contain at least one file');
  }
  if (files.length > config.maxBundleFiles) {
    throw new VxCloudError('BUNDLE_TOO_MANY_FILES', 413);
  }
  let currentManifestFiles = {};
  if (env.active_release_id) {
    const rel = await db.query(
      'SELECT manifest_json FROM wcp_releases WHERE release_id = $1 AND env_id = $2',
      [env.active_release_id, envId],
      {timeoutMs: config.databaseTimeoutMs},
    );
    if (rel.rows.length === 1) {
      const parsed = parseJsonColumn(rel.rows[0].manifest_json, {});
      if (parsed.files && typeof parsed.files === 'object') currentManifestFiles = parsed.files;
    }
  }

  let totalBytes = 0;
  const normalizedFiles = [];
  const seenPaths = new Set();
  for (const item of files) {
    const relPath = normalizeBundlePath(item?.path);
    if (seenPaths.has(relPath)) throw new VxCloudError('DUPLICATE_BUNDLE_PATH', 400, relPath);
    seenPaths.add(relPath);
    const data = Buffer.from(String(item?.data_base64 || item?.data || ''), 'base64');
    totalBytes += data.length;
    if (totalBytes > config.maxBundleBytes) throw new VxCloudError('BUNDLE_TOO_LARGE', 413);
    const digest = sha256Hex(data);
    if (item?.sha256 && item.sha256 !== digest) {
      throw new VxCloudError('BUNDLE_CHECKSUM_MISMATCH', 400, relPath);
    }
    normalizedFiles.push({path: relPath, sha256: digest, size: data.length, bytes: data});
  }
  normalizedFiles.sort((a, b) => a.path.localeCompare(b.path));
  const detected = detectFunctionsFromPaths(normalizedFiles.map(f => f.path));
  if (detected.functions.length === 0) {
    throw new VxCloudError('NO_CLOUD_FUNCTIONS', 400, 'No valid <name>/index.js or cloudfunctions/<name>/index.js found');
  }

  const diffFiles = [];
  const nextManifestMap = {};
  for (const f of normalizedFiles) {
    nextManifestMap[f.path] = {sha256: f.sha256, size: f.size};
    const prev = currentManifestFiles[f.path];
    const action = !prev ? 'add' : prev.sha256 === f.sha256 ? 'unchanged' : 'replace';
    diffFiles.push({path: f.path, action, size: f.size, sha256: f.sha256});
  }
  for (const oldPath of Object.keys(currentManifestFiles).sort()) {
    if (!nextManifestMap[oldPath]) {
      diffFiles.push({path: oldPath, action: 'delete', size: 0, sha256: currentManifestFiles[oldPath].sha256 || ''});
    }
  }

  const deploymentId = 'dep_' + randomHex(10);
  const artifactSha = sha256Hex(normalizedFiles.map(f => `${f.path}:${f.sha256}`).join('\n'));
  const stageDir = path.join(config.stagingRoot, envId, deploymentId);
  const filesDir = path.join(stageDir, 'files');
  ensureDir(filesDir);
  for (const f of normalizedFiles) {
    const target = path.join(filesDir, f.path);
    ensureDir(path.dirname(target));
    fs.writeFileSync(target, f.bytes, {mode: 0o600});
  }
  const meta = {
    deployment_id: deploymentId,
    env_id: envId,
    owner_user_id: userId,
    artifact_sha256: artifactSha,
    source_fingerprint: String(fingerprint || ''),
    functions_root: detected.functionsRoot,
    functions: detected.functions,
    files: nextManifestMap,
    total_bytes: totalBytes,
    created_ms: Date.now(),
  };
  fs.writeFileSync(path.join(stageDir, 'meta.json'), JSON.stringify(meta), {mode: 0o600});

  const warnings = [];
  if (!env.wx_app_id || !env.wx_app_secret_enc) {
    warnings.push('WECHAT_APP_ID / WECHAT_APP_SECRET 尚未配置，小程序 wx.login 鉴权前请补充凭据。');
  }
  return {
    deployment_id: deploymentId,
    env_id: envId,
    artifact_sha256: artifactSha,
    functions: detected.functions,
    functions_root: detected.functionsRoot,
    files: diffFiles,
    total_bytes: totalBytes,
    warnings,
    preserved: ['environment', 'database', 'storage', 'other-tenants'],
  };
}

function copyTree(src, dst) {
  ensureDir(dst);
  for (const name of fs.readdirSync(src)) {
    const s = path.join(src, name);
    const d = path.join(dst, name);
    const st = fs.statSync(s);
    if (st.isDirectory()) copyTree(s, d);
    else fs.writeFileSync(d, fs.readFileSync(s), {mode: 0o600});
  }
}

export async function commitDeployment(db, userId, {env_id: envId, deployment_id: deploymentId, note = ''}, config, expectedRelease) {
  await requireOwnedEnv(db, userId, envId, config);
  assertIdentifier(deploymentId, 'deployment_id');
  const stageDir = path.join(config.stagingRoot, envId, deploymentId);
  const metaPath = path.join(stageDir, 'meta.json');
  if (!fs.existsSync(metaPath)) throw new VxCloudError('DEPLOYMENT_NOT_FOUND', 404);
  const meta = JSON.parse(fs.readFileSync(metaPath, 'utf8'));
  if (meta.env_id !== envId || meta.owner_user_id !== userId) {
    throw new VxCloudError('DEPLOYMENT_FORBIDDEN', 403);
  }

  const releaseId = 'rel_' + randomHex(10);
  const releaseDir = path.join(config.releasesRoot, envId, releaseId);
  copyTree(path.join(stageDir, 'files'), releaseDir);
  const now = Date.now();
  const manifest = {
    functions_root: meta.functions_root,
    functions: meta.functions,
    files: meta.files,
    total_bytes: meta.total_bytes,
  };
  await db.transaction(async tx => {
    await tx.execute(
      `INSERT INTO wcp_releases (release_id, env_id, artifact_sha256, manifest_json, note, status, deployed_by, created_ms)
       VALUES ($1,$2,$3,$4::jsonb,$5,'ready',$6,$7)`,
      [releaseId, envId, meta.artifact_sha256, JSON.stringify(manifest), String(note || '').slice(0, 256), userId, String(now)],
      {timeoutMs: config.databaseTimeoutMs},
    );
    const guarded = expectedRelease !== undefined;
    await tx.execute(
      'UPDATE wcp_envs SET active_release_id = $1, updated_ms = $2 WHERE env_id = $3'
        + (guarded ? ' AND active_release_id = $4' : ''),
      guarded ? [releaseId, String(now), envId, expectedRelease] : [releaseId, String(now), envId],
      {timeoutMs: config.databaseTimeoutMs},
    );
    // dbx pgsql counts returned rows, not matched rows. Verify inside the
    // same transaction so a stale edit rolls back the release insert too.
    if (guarded) {
      const updated = await tx.query('SELECT active_release_id FROM wcp_envs WHERE env_id = $1',
        [envId], {timeoutMs: config.databaseTimeoutMs});
      if (updated.rows[0]?.active_release_id !== releaseId) throw new VxCloudError('RELEASE_CHANGED', 409);
    }
  }, {timeoutMs: config.databaseTimeoutMs}).catch(error => {
    if (error.code === 'RELEASE_CHANGED') {
      try { fs.rmSync(releaseDir, {recursive: true, force: true}); } catch (_) {}
      try { fs.rmSync(stageDir, {recursive: true, force: true}); } catch (_) {}
    }
    throw error;
  });

  try { fs.rmSync(stageDir, {recursive: true, force: true}); } catch (_) {}
  return {
    deployment_id: deploymentId,
    env_id: envId,
    release_id: releaseId,
    active_release_id: releaseId,
    artifact_sha256: meta.artifact_sha256,
    functions: meta.functions,
    status: 'completed',
    created_at: now,
  };
}

export async function listReleases(db, userId, envId, limit = 20, config) {
  const env = await requireOwnedEnv(db, userId, envId, config);
  const lim = Math.max(1, Math.min(Number(limit || 20), 100));
  const res = await db.query(
    `SELECT release_id, artifact_sha256, manifest_json, note, status, deployed_by, created_ms
     FROM wcp_releases WHERE env_id = $1 ORDER BY created_ms DESC LIMIT $2`,
    [envId, String(lim)],
    {timeoutMs: config.databaseTimeoutMs},
  );
  return res.rows.map(r => {
    const m = parseJsonColumn(r.manifest_json, {});
    return {
      release_id: r.release_id,
      artifact_sha256: r.artifact_sha256,
      functions: Array.isArray(m.functions) ? m.functions : [],
      note: r.note || '',
      status: r.status || 'ready',
      active: r.release_id === env.active_release_id,
      deployed_by: r.deployed_by,
      created_at: Number(r.created_ms || 0),
    };
  });
}

export async function rollbackRelease(db, userId, body, config, preview=false) {
  const {env_id:envId,release_id:releaseId,expected_release_id:expected}=body;
  const env=await requireOwnedEnv(db,userId,envId,config);
  if(env.status!=='active') throw new VxCloudError('ENV_NOT_FOUND',404);
  assertIdentifier(releaseId,'release_id');
  const previous=env.active_release_id;
  const options={timeoutMs:config.databaseTimeoutMs};
  const res=await db.query(
    "SELECT artifact_sha256,manifest_json FROM wcp_releases WHERE release_id=$1 AND env_id=$2 AND status='ready'",
    [releaseId,envId],options);
  if(!res.rows.length) throw new VxCloudError('RELEASE_NOT_FOUND',404);
  if(expected!==undefined && previous!==expected) throw new VxCloudError('RELEASE_CHANGED',409);
  const target=res.rows[0], manifest=parseJsonColumn(target.manifest_json);
  const root=path.join(config.releasesRoot,envId,releaseId);
  if(!fs.existsSync(root)) throw new VxCloudError('RELEASE_ARTIFACT_MISSING',410);
  // Inspect the actual tree, including unexpected files. Do not follow symlinks.
  const invalid=()=>{throw new VxCloudError('RELEASE_ARTIFACT_INVALID',409)};
  const files=manifest.files || {}, paths=Object.keys(files).sort((a,b)=>a.localeCompare(b));
  if(!paths.length || paths.length>config.maxBundleFiles ||
     sha256Hex(paths.map(key=>key+':'+files[key].sha256).join('\n'))!==target.artifact_sha256) invalid();
  let count=0,bytes=0;
  const fileInfo=file=>fs.lstatSync ? fs.lstatSync(file) : fs.lstat(file);
  async function verify(dir,prefix=''){
    const stat=await fileInfo(dir);
    if(stat.isSymbolicLink()||!stat.isDirectory()) invalid();
    for(const part of fs.readdirSync(dir)){
      const key=prefix+part, full=path.join(dir,part);
      const info=await fileInfo(full);
      if(info.isSymbolicLink()||key.length>512) invalid();
      if(info.isDirectory()){await verify(full,key+'/');continue}
      if(!info.isFile()||!Object.hasOwn(files,key)||normalizeBundlePath(key)!==key) invalid();
      const data=fs.readFileSync(full);
      bytes+=data.length;
      if(bytes>config.maxBundleBytes||sha256Hex(data)!==files[key].sha256) invalid();
      count++;
    }
  }
  await verify(root);
  if(count!==paths.length) invalid();
  const plan={env_id:envId,release_id:releaseId,previous_release_id:previous,
    artifact_sha256:target.artifact_sha256,files:count,bytes,functions:manifest.functions};
  if(preview) return plan;
  const now=Date.now();
  const result=await db.query(`UPDATE wcp_envs SET active_release_id=$1,updated_ms=$2
    WHERE env_id=$3 AND project_id=$4 AND active_release_id=$5 AND status='active' RETURNING active_release_id`,
    [releaseId,String(now),envId,env.project_id,previous],options);
  if(result.rows[0]?.active_release_id!==releaseId) throw new VxCloudError('RELEASE_CHANGED',409);
  return {...plan,active_release_id:releaseId,status:'completed',updated_at:now};
}

export async function recordFunctionLog(db, entry, config) {
  const logId = 'log_' + randomHex(10);
  const write = () => db.execute(
    `INSERT INTO wcp_function_logs (log_id, env_id, function_name, request_id, open_id, status, duration_ms, error_code, message, created_ms, trace_json)
     VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11)`,
    [
      logId,
      String(entry.envId || ''),
      String(entry.functionName || '').slice(0, 128),
      String(entry.requestId || '').slice(0, 128),
      String(entry.openId || '').slice(0, 128),
      String(entry.status || 200),
      String(Math.max(0, Math.round(entry.durationMs || 0))),
      String(entry.errorCode || '').slice(0, 64),
      String(entry.message || '').slice(0, 2000),
      String(Date.now()), JSON.stringify(entry.trace || null),
    ],
    {timeoutMs: config.databaseTimeoutMs},
  );
  try { await insertWithRetry(write); }
  catch (error) {
    console.warn('Function log write failed', entry.requestId, serializationAbort(error) ? '40001' : 'DB_ERROR');
  }
}

export async function queryFunctionLogs(db, userId, {env_id: envId, function_name: fnName = '', request_id: request = '', limit = 50, since_ms: sinceMs = 0}, config) {
  await requireOwnedEnv(db, userId, envId, config);
  const lim = Math.max(1, Math.min(Number(limit || 50), 200));
  const params = [envId];
  const where = ['env_id = $1'];
  if (request !== '') {
    if (typeof request !== 'string' || request.length>128) throw new VxCloudError('INVALID_REQUEST_ID',400);
    params.push(request);
    where.push('request_id = $2');
  }
  if (fnName) {
    params.push(String(fnName));
    where.push(`function_name = $${params.length}`);
  }
  if (Number(sinceMs) > 0) {
    params.push(String(Number(sinceMs)));
    where.push(`created_ms > $${params.length}`);
  }
  params.push(String(lim));
  const res = await db.query(
    `SELECT log_id, env_id, function_name, request_id, open_id, status, duration_ms, error_code, message, created_ms, trace_json
     FROM wcp_function_logs
     WHERE ${where.join(' AND ')}
     ORDER BY created_ms DESC
     LIMIT $${params.length}`,
    params,
    {timeoutMs: config.databaseTimeoutMs},
  );
  return res.rows.map(r => ({
    log_id: r.log_id,
    env_id: r.env_id,
    function_name: r.function_name,
    request_id: r.request_id,
    trace: r.trace_json ? JSON.parse(r.trace_json) : null,
    open_id: r.open_id,
    status: Number(r.status || 0),
    duration_ms: Number(r.duration_ms || 0),
    error_code: r.error_code || '',
    message: r.message || '',
    created_at: Number(r.created_ms || 0),
  }));
}

// Workbench and the browser share immutable release bundles. Only entry files
// are editable in the browser. Paths always come from the server manifest.
export async function consoleFunction(db, userId, action, body, config) {
  const {env_id: envId, name, source, event} = body;
  const env = await requireOwnedEnv(db, userId, envId, config);
  const releaseId = env.active_release_id || '';
  if (action !== 'list') {
    if (typeof name !== 'string' || !FUNC_NAME_RE.test(name)) throw new VxCloudError('INVALID_FUNCTION_NAME');
    if (body.release_id !== releaseId) throw new VxCloudError('RELEASE_CHANGED', 409);
  }
  if (action === 'invoke') {
    if (!event || typeof event !== 'object' || Array.isArray(event)) throw new VxCloudError('INVALID_EVENT');
    return;
  }

  let files = {};
  if (releaseId) {
    const res = await db.query('SELECT manifest_json FROM wcp_releases WHERE release_id = $1 AND env_id = $2',
      [releaseId, envId], {timeoutMs: config.databaseTimeoutMs});
    files = parseJsonColumn(res.rows[0]?.manifest_json, {}).files;
    if (!files || !Object.keys(files).length) throw new VxCloudError('RELEASE_MANIFEST_MISSING', 503);
  }
  const paths = Object.keys(files);
  const {functions, functionsRoot} = detectFunctionsFromPaths(paths);
  if (action === 'list') return {release_id: releaseId, functions};
  const prefix = (!releaseId || functionsRoot === 'cloudfunctions' ? 'cloudfunctions/' : '') + name + '/';
  function filePath(relative) {
    if (typeof relative !== 'string' || !/^(?:[\w.-]+\/)*[\w.-]+\.(?:js|cjs|json)$/.test(relative)
        || relative.split('/').some(part => part.startsWith('.'))) {
      throw new VxCloudError('INVALID_SOURCE_PATH');
    }
    return normalizeBundlePath(prefix + relative);
  }
  const members = paths.filter(p => p.startsWith(prefix)).map(p => p.slice(prefix.length)).sort();
  function read(relative) {
    const file = path.join(config.releasesRoot, envId, releaseId, normalizeBundlePath(relative));
    if (!fs.existsSync(file)) throw new VxCloudError('RELEASE_ARTIFACT_MISSING', 503);
    const bytes = fs.readFileSync(file);
    if (sha256Hex(bytes) !== files[relative].sha256) throw new VxCloudError('RELEASE_ARTIFACT_CHANGED', 409);
    return bytes;
  }
  if (action === 'read') {
    const relative = body.path ?? 'index.js';
    const key = filePath(relative);
    if (!functions.includes(name) || !members.includes(relative)) throw new VxCloudError('FILE_NOT_FOUND', 404);
    const data = read(key);
    const text = data.toString('utf8');
    if (sha256Hex(Buffer.from(text)) !== files[key].sha256) throw new VxCloudError('INVALID_UTF8');
    return {source:text, path:relative, files:members, release_id:releaseId};
  }
  // Keep the single-entry API compatible. Null deletes a non-entry file.
  const changes = body.changes === undefined ? [{path:'index.js', source}] : body.changes;
  if (action !== 'publish' || !Array.isArray(changes) || !changes.length || changes.length > config.maxBundleFiles) {
    throw new VxCloudError('INVALID_CHANGES');
  }
  const edits = new Map();
  for (const change of changes) {
    const key = filePath(change?.path);
    if (edits.has(key)) throw new VxCloudError('DUPLICATE_BUNDLE_PATH');
    const text = change.source;
    if (text === null) {
      if (change.path === 'index.js' || !members.includes(change.path)) throw new VxCloudError('INVALID_DELETE');
    } else {
      if (typeof text !== 'string' || (change.path === 'index.js' && !text.trim())) throw new VxCloudError('INVALID_SOURCE');
      try {
        if (key.endsWith('.json')) JSON.parse(text);
        else new Function('require', 'module', 'exports', '__filename', '__dirname', 'process', text.replace(/^#![^\n]*\n/, ''));
      } catch (error) {
        throw new VxCloudError('INVALID_SOURCE', 400, change.path + ' · ' + error.message);
      }
    }
    edits.set(key, text);
  }
  const next = new Set(paths);
  for (const [key, text] of edits) {
    if (text === null) next.delete(key);
    else next.add(key);
  }
  if (!next.has(prefix + 'index.js')) throw new VxCloudError('ENTRY_REQUIRED');
  for (const key of next) {
    const parts = key.split('/');
    parts.pop();
    while (parts.length) {
      if (next.has(parts.join('/'))) throw new VxCloudError('FILE_DIRECTORY_CONFLICT');
      parts.pop();
    }
  }
  const bundle = Array.from(next, key => ({
    path:key, data_base64:(edits.has(key) ? Buffer.from(edits.get(key)) : read(key)).toString('base64'),
  }));
  const preview = await prepareDeployment(db, userId, {env_id: envId, files: bundle}, config);
  return commitDeployment(db, userId, {
    env_id: envId, deployment_id: preview.deployment_id, note: 'Console · ' + name,
  }, config, releaseId);
}
