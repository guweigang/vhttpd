import {pbkdf2Sha256Hex, randomHex, sha256Hex, timingSafeEqual} from './crypto.mjs';
import {VxCloudError, extractBearer} from './config.mjs';

const EMAIL_RE = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;

export function normalizeEmail(raw) {
  const email = String(raw || '').trim().toLowerCase();
  if (!email || email.length > 200 || !EMAIL_RE.test(email)) {
    throw new VxCloudError('INVALID_EMAIL', 400);
  }
  return email;
}

export function validatePassword(raw) {
  const pwd = String(raw || '');
  if (pwd.length < 8 || pwd.length > 128) {
    throw new VxCloudError('INVALID_PASSWORD', 400, 'Password must be 8-128 characters');
  }
  return pwd;
}

export function requireAdminToken(ctx, config) {
  if (!config.adminToken) throw new VxCloudError('ADMIN_DISABLED', 403);
  const got = extractBearer(ctx) || String(ctx.headers?.['x-vxcloud-admin-token'] || '').trim();
  if (!got || !timingSafeEqual(got, config.adminToken)) {
    throw new VxCloudError('UNAUTHORIZED', 401);
  }
}

export async function createInviteCode(db, {code, maxUses = 1, note = '', expiresMs = 0}, config) {
  const finalCode = String(code || ('VXC-' + randomHex(6).toUpperCase())).trim();
  if (!/^[A-Za-z0-9_-]{4,64}$/.test(finalCode)) throw new VxCloudError('INVALID_INVITE_CODE', 400);
  const uses = Number(maxUses);
  if (!Number.isSafeInteger(uses) || uses < 1 || uses > 10000) throw new VxCloudError('INVALID_PARAM', 400);
  const now = Date.now();
  await db.execute(
    'INSERT INTO wcp_invite_codes (code, max_uses, used_count, note, expires_ms, created_ms) VALUES ($1,$2,0,$3,$4,$5)',
    [finalCode, String(uses), String(note || '').slice(0, 256), String(expiresMs || 0), String(now)],
    {timeoutMs: config.databaseTimeoutMs},
  );
  return {code: finalCode, maxUses: uses, note: String(note || ''), expiresMs: Number(expiresMs || 0), createdMs: now};
}

function isRetryableTxConflict(err) {
  if (!err || err instanceof VxCloudError) return false;
  const code = String(err.code || err.sqlState || '');
  if (code === '40001' || code === '40P01') return true;
  const msg = String(err.message || err).toLowerCase();
  return msg.includes('40001') || msg.includes('serialization') || msg.includes('concurrent update') || msg.includes('write conflict') || msg.includes('deadlock');
}

export async function registerDeveloper(db, {email, password, displayName = '', inviteCode = ''}, config) {
  const normalizedEmail = normalizeEmail(email);
  const pwd = validatePassword(password);
  const name = String(displayName || normalizedEmail.split('@')[0]).trim().slice(0, 128);
  const code = String(inviteCode || '').trim();
  if (config.requireInvite && !code) {
    throw new VxCloudError('INVITE_REQUIRED', 403, 'Invite code is required');
  }
  const now = Date.now();
  const userId = 'usr_' + randomHex(12);
  const salt = randomHex(16);
  const passwordHash = pbkdf2Sha256Hex(pwd, salt, config.passwordIterations);
  const sessionToken = 'vxcs_' + randomHex(28);
  const sessionHash = sha256Hex(sessionToken);
  const expiresMs = now + config.consoleSessionSeconds * 1000;

  for (let attempt = 0; ; attempt++) {
    try {
      await db.transaction(async tx => {
        const existing = await tx.query('SELECT user_id FROM wcp_users WHERE email = $1', [normalizedEmail], {timeoutMs: config.databaseTimeoutMs});
        if (existing.rows.length > 0) throw new VxCloudError('EMAIL_EXISTS', 409);

        if (config.requireInvite) {
          const inv = await tx.query(
            'SELECT code, max_uses, used_count, expires_ms FROM wcp_invite_codes WHERE code = $1 FOR UPDATE',
            [code],
            {timeoutMs: config.databaseTimeoutMs},
          );
          if (inv.rows.length !== 1) throw new VxCloudError('INVALID_INVITE_CODE', 403);
          const row = inv.rows[0];
          const expires = Number(row.expires_ms || 0);
          if (expires > 0 && expires <= now) throw new VxCloudError('INVITE_EXPIRED', 403);
          if (Number(row.used_count) >= Number(row.max_uses)) throw new VxCloudError('INVITE_EXHAUSTED', 403);
          await tx.execute('UPDATE wcp_invite_codes SET used_count = used_count + 1 WHERE code = $1', [code], {timeoutMs: config.databaseTimeoutMs});
        }

        await tx.execute(
          'INSERT INTO wcp_users (user_id, email, display_name, password_salt, password_hash, role, invite_code, status, created_ms) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9)',
          [userId, normalizedEmail, name, salt, passwordHash, 'developer', code, 'active', String(now)],
          {timeoutMs: config.databaseTimeoutMs},
        );
        await tx.execute(
          'INSERT INTO wcp_console_sessions (token_hash, user_id, expires_ms, created_ms) VALUES ($1,$2,$3,$4)',
          [sessionHash, userId, String(expiresMs), String(now)],
          {timeoutMs: config.databaseTimeoutMs},
        );
      }, {timeoutMs: config.databaseTimeoutMs});
      break;
    } catch (err) {
      if (attempt < 3 && isRetryableTxConflict(err)) continue;
      throw err;
    }
  }

  return {
    token: sessionToken,
    expiresAt: expiresMs,
    user: {userId, email: normalizedEmail, displayName: name, role: 'developer'},
  };
}

export async function loginDeveloper(db, {email, password}, config) {
  const normalizedEmail = normalizeEmail(email);
  const pwd = String(password || '');
  const res = await db.query(
    'SELECT user_id, email, display_name, password_salt, password_hash, role, status FROM wcp_users WHERE email = $1',
    [normalizedEmail],
    {timeoutMs: config.databaseTimeoutMs},
  );
  if (res.rows.length !== 1) throw new VxCloudError('INVALID_CREDENTIALS', 401);
  const row = res.rows[0];
  if (row.status !== 'active') throw new VxCloudError('ACCOUNT_DISABLED', 403);
  const computed = pbkdf2Sha256Hex(pwd, row.password_salt, config.passwordIterations);
  if (!timingSafeEqual(computed, row.password_hash)) {
    throw new VxCloudError('INVALID_CREDENTIALS', 401);
  }
  return consoleSession(db,row,config)
}

async function consoleSession(db,row,config) {
  const now = Date.now();
  const sessionToken = 'vxcs_' + randomHex(28);
  const sessionHash = sha256Hex(sessionToken);
  const expiresMs = now + config.consoleSessionSeconds * 1000;
  await db.execute(
    'INSERT INTO wcp_console_sessions (token_hash, user_id, expires_ms, created_ms) VALUES ($1,$2,$3,$4)',
    [sessionHash, row.user_id, String(expiresMs), String(now)],
    {timeoutMs: config.databaseTimeoutMs},
  );
  return {
    token: sessionToken,
    expiresAt: expiresMs,
    user: {userId: row.user_id, email: row.email, displayName: row.display_name, role: row.role},
  };
}

export async function authenticateConsole(ctx, db, config) {
  const token = extractBearer(ctx);
  if (!token) throw new VxCloudError('UNAUTHORIZED', 401);
  const tokenHash = sha256Hex(token);
  const now = Date.now();
  const res = await db.query(
    `SELECT u.user_id, u.email, u.display_name, u.role, u.status
     FROM wcp_console_sessions s
     JOIN wcp_users u ON u.user_id = s.user_id
     WHERE s.token_hash = $1 AND s.expires_ms > $2`,
    [tokenHash, String(now)],
    {timeoutMs: config.databaseTimeoutMs},
  );
  if (res.rows.length !== 1 || res.rows[0].status !== 'active') {
    throw new VxCloudError('UNAUTHORIZED', 401);
  }
  const r = res.rows[0];
  return Object.freeze({userId: r.user_id, email: r.email, displayName: r.display_name, role: r.role});
}

export async function createAccessToken(db, user, {name = 'workbench', scopes = 'envs,deploy,rollback,vars,logs,takeover', ttlDays = 90} = {}, config) {
  const tokenId = 'tok_' + randomHex(10);
  const rawToken = 'vxc_pat_' + randomHex(24);
  const tokenHash = sha256Hex(rawToken);
  const now = Date.now();
  const days = Number(ttlDays || 90);
  const expiresMs = days > 0 ? now + Math.min(days, 365) * 86400 * 1000 : 0;
  const cleanName = String(name || 'workbench').trim().slice(0, 128) || 'workbench';
  const cleanScopes = String(scopes || 'envs,deploy,rollback,vars,logs,takeover').trim().slice(0, 256);
  await db.execute(
    'INSERT INTO wcp_access_tokens (token_id, token_hash, user_id, name, scopes, expires_ms, revoked_ms, last_used_ms, created_ms) VALUES ($1,$2,$3,$4,$5,$6,0,0,$7)',
    [tokenId, tokenHash, user.userId, cleanName, cleanScopes, String(expiresMs), String(now)],
    {timeoutMs: config.databaseTimeoutMs},
  );
  return {
    tokenId,
    token: rawToken,
    name: cleanName,
    scopes: cleanScopes,
    expiresAt: expiresMs,
    relayURL: config.relayURL,
    createdMs: now,
  };
}

export async function listAccessTokens(db, user, config) {
  const res = await db.query(
    'SELECT token_id, name, scopes, expires_ms, revoked_ms, last_used_ms, created_ms FROM wcp_access_tokens WHERE user_id = $1 ORDER BY created_ms DESC LIMIT 50',
    [user.userId],
    {timeoutMs: config.databaseTimeoutMs},
  );
  return res.rows.map(r => ({
    tokenId: r.token_id,
    name: r.name,
    scopes: r.scopes,
    expiresAt: Number(r.expires_ms || 0),
    revoked: Number(r.revoked_ms || 0) > 0,
    lastUsedAt: Number(r.last_used_ms || 0),
    createdAt: Number(r.created_ms || 0),
  }));
}

export async function revokeAccessToken(db, user, tokenId, config) {
  const now = Date.now();
  const res = await db.execute(
    'UPDATE wcp_access_tokens SET revoked_ms = $1 WHERE token_id = $2 AND user_id = $3 AND revoked_ms = 0',
    [String(now), String(tokenId || ''), user.userId],
    {timeoutMs: config.databaseTimeoutMs},
  );
  return {revoked: Number(res.affectedRows || res.affected_rows || 0) > 0};
}

export async function verifyAccessToken(db, rawToken, config) {
  const token = String(rawToken || '').trim();
  if (!token) return null;
  const tokenHash = sha256Hex(token);
  const now = Date.now();
  const res = await db.query(
    `SELECT t.token_id, t.user_id, t.scopes, t.expires_ms, t.revoked_ms, u.email, u.display_name, u.status
     FROM wcp_access_tokens t
     JOIN wcp_users u ON u.user_id = t.user_id
     WHERE t.token_hash = $1`,
    [tokenHash],
    {timeoutMs: config.databaseTimeoutMs},
  );
  if (res.rows.length !== 1) return null;
  const r = res.rows[0];
  if (r.status !== 'active' || Number(r.revoked_ms || 0) > 0) return null;
  const exp = Number(r.expires_ms || 0);
  if (exp > 0 && exp <= now) return null;
  await db.execute(
    'UPDATE wcp_access_tokens SET last_used_ms = $1 WHERE token_id = $2',
    [String(now), r.token_id],
    {timeoutMs: config.databaseTimeoutMs},
  ).catch(() => {});
  return {
    principalId: r.user_id,
    email: r.email,
    displayName: r.display_name,
    scopes: r.scopes,
    tokenId: r.token_id,
  };
}

async function vmanExchange(data, client, key) {
  const {mode,code,verifier}=data
  if (!/^[a-f0-9]{64}$/.test(key)||!['login','bind'].includes(mode)||
      ![code,verifier].every(v=>typeof v==='string'&&/^[a-f0-9]{64}$/.test(v))) throw Error('invalid_request')
  const response=await fetch('http://127.0.0.1:19887/internal/exchange',{
    method:'POST',redirect:'error',
    headers:{'Content-Type':'application/json',Authorization:'Bearer '+key},
    body:JSON.stringify({client,mode,code,verifier}),
  })
  if(!response.ok)throw Error('expired_grant')
  const {credential}=await response.json()
  if(!/^[a-f0-9]{64}$/.test(credential))throw Error('invalid_grant')
  return credential
}

export async function vmanSession(ctx,db,config,data){
  if(ctx.header('origin')!=='https://cloud.vman.pub'||!process.env.VMAN_CLOUD)throw new VxCloudError('FORBIDDEN',403)
  const owner=data.mode==='bind'?await authenticateConsole(ctx,db,config):null
  let proof
  try{proof=await vmanExchange(data,'cloud',process.env.VMAN_CLOUD)}
  catch{throw new VxCloudError('INVALID_LOGIN',401)}
  const key=sha256Hex(proof)
  await db.execute('CREATE TABLE IF NOT EXISTS wcp_vman_links (subject_hash TEXT PRIMARY KEY, user_id TEXT NOT NULL)',[])
  const rows=await db.query('SELECT user_id FROM wcp_vman_links WHERE subject_hash=$1',[key])
  if(owner){
    if(rows.rows.length===0)await db.execute('INSERT INTO wcp_vman_links (subject_hash,user_id) VALUES ($1,$2)',[key,owner.userId])
    else if(rows.rows[0].user_id!==owner.userId)throw new VxCloudError('IDENTITY_CONFLICT',409)
    return {ok:true}
  }
  if(rows.rows.length!==1)throw new VxCloudError('IDENTITY_UNLINKED',403)
  const res=await db.query('SELECT user_id,email,display_name,role,status FROM wcp_users WHERE user_id=$1',[rows.rows[0].user_id])
  if(res.rows.length!==1||res.rows[0].status!=='active')throw new VxCloudError('ACCOUNT_DISABLED',403)
  return consoleSession(db,res.rows[0],config)
}
