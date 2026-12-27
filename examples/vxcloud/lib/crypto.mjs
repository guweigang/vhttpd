import native from 'node:crypto';

const toBytes = (value, encoding) => typeof value === 'string' ? Buffer.from(value, encoding || 'utf8') : Buffer.from(value);

function concat(...parts) {
  const out = new Uint8Array(parts.reduce((sum, p) => sum + p.length, 0));
  let offset = 0;
  for (const part of parts) {
    out.set(part, offset);
    offset += part.length;
  }
  return out;
}

export function sha256(value) {
  return native.createHash('sha256').update(toBytes(value)).digest();
}

export function sha256Hex(value) {
  return native.createHash('sha256').update(toBytes(value)).digest('hex');
}

export function hmacSha256(key, data) {
  let k = toBytes(key);
  if (k.length > 64) k = sha256(k);
  const inner = new Uint8Array(64).fill(0x36);
  const outer = new Uint8Array(64).fill(0x5c);
  for (let i = 0; i < k.length; i++) {
    inner[i] ^= k[i];
    outer[i] ^= k[i];
  }
  const first = sha256(concat(inner, toBytes(data)));
  return sha256(concat(outer, first));
}

export function randomBytes(size) {
  if (!Number.isSafeInteger(size) || size < 0 || size > 65536) {
    throw new RangeError('invalid random byte length');
  }
  const out = new Uint8Array(size);
  for (let offset = 0; offset < size; offset += 6) {
    const chunk = Buffer.from(native.randomUUID().replace(/-/g, '').slice(0, 12), 'hex');
    out.set(chunk.subarray(0, Math.min(6, size - offset)), offset);
  }
  return Buffer.from(out);
}

export function randomHex(byteCount) {
  return randomBytes(byteCount).toString('hex');
}

export function timingSafeEqual(left, right) {
  const a = toBytes(left);
  const b = toBytes(right);
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a[i] ^ b[i];
  return diff === 0;
}

// PBKDF2-HMAC-SHA256 (RFC 2898, 1 block = 32 bytes) compatible with vjsx & Node.
export function pbkdf2Sha256Hex(password, saltHex, iterations = 10000) {
  const pwd = toBytes(password);
  const salt = Buffer.from(saltHex, 'hex');
  const blockIndex = new Uint8Array([0, 0, 0, 1]);
  let u = hmacSha256(pwd, concat(salt, blockIndex));
  const out = new Uint8Array(u);
  for (let i = 1; i < iterations; i++) {
    u = hmacSha256(pwd, u);
    for (let j = 0; j < out.length; j++) out[j] ^= u[j];
  }
  return Buffer.from(out).toString('hex');
}

export function deriveMasterKey(rawMasterKey) {
  const text = String(rawMasterKey || '').trim();
  if (text.length < 16) {
    throw new Error('VXCLOUD_MASTER_KEY must be at least 16 characters');
  }
  return sha256('vxcloud:master:v1:' + text);
}

function keystreamBlock(encKey, nonce, counter) {
  const ctr = new Uint8Array(4);
  ctr[0] = (counter >>> 24) & 0xff;
  ctr[1] = (counter >>> 16) & 0xff;
  ctr[2] = (counter >>> 8) & 0xff;
  ctr[3] = counter & 0xff;
  return hmacSha256(encKey, concat(nonce, ctr));
}

// Authenticated Encrypt-then-MAC (HMAC-SHA256 CTR + HMAC-SHA256 Tag).
// Format: "v1:<nonce_hex>:<ciphertext_hex>:<tag_hex>"
export function encryptSecret(plaintext, masterKey, aad = '') {
  const encKey = hmacSha256(masterKey, 'vxcloud:enc:v1');
  const macKey = hmacSha256(masterKey, 'vxcloud:mac:v1');
  const nonce = randomBytes(16);
  const plain = toBytes(String(plaintext));
  const cipher = new Uint8Array(plain.length);
  for (let offset = 0, counter = 1; offset < plain.length; offset += 32, counter++) {
    const block = keystreamBlock(encKey, nonce, counter);
    const len = Math.min(32, plain.length - offset);
    for (let i = 0; i < len; i++) cipher[offset + i] = plain[offset + i] ^ block[i];
  }
  const tag = hmacSha256(macKey, concat(toBytes('v1:' + aad + ':'), nonce, cipher));
  return 'v1:' + Buffer.from(nonce).toString('hex') + ':' + Buffer.from(cipher).toString('hex') + ':' + Buffer.from(tag).toString('hex');
}

export function decryptSecret(encoded, masterKey, aad = '') {
  if (!encoded) return '';
  const parts = String(encoded).split(':');
  if (parts.length !== 4 || parts[0] !== 'v1') throw new Error('invalid encrypted payload');
  const nonce = Buffer.from(parts[1], 'hex');
  const cipher = Buffer.from(parts[2], 'hex');
  const tag = Buffer.from(parts[3], 'hex');
  if (nonce.length !== 16 || tag.length !== 32) throw new Error('invalid encrypted payload');
  const encKey = hmacSha256(masterKey, 'vxcloud:enc:v1');
  const macKey = hmacSha256(masterKey, 'vxcloud:mac:v1');
  const expectedTag = hmacSha256(macKey, concat(toBytes('v1:' + aad + ':'), nonce, cipher));
  if (!timingSafeEqual(tag, expectedTag)) throw new Error('secret authentication failed');
  const plain = new Uint8Array(cipher.length);
  for (let offset = 0, counter = 1; offset < cipher.length; offset += 32, counter++) {
    const block = keystreamBlock(encKey, nonce, counter);
    const len = Math.min(32, cipher.length - offset);
    for (let i = 0; i < len; i++) plain[offset + i] = cipher[offset + i] ^ block[i];
  }
  return Buffer.from(plain).toString('utf8');
}
