export class CloudError extends Error {
  constructor(code, message = code) {
    super(message);
    this.name = 'CloudError';
    this.code = code;
    this.errCode = code;
    this.errMsg = message;
  }
}

export function invalid(message) { throw new CloudError('INVALID_PARAM', message); }
export function unsupported(api) { throw new CloudError('NOT_SUPPORTED', api + ' is not supported'); }
export function record(value) {
  return value !== null && typeof value === 'object' && !Array.isArray(value)
    && (Object.getPrototypeOf(value) === Object.prototype || Object.getPrototypeOf(value) === null);
}

export function name(value, kind = 'name') {
  const pattern = kind === 'function name' ? /^[A-Za-z][A-Za-z0-9_-]{0,63}$/ : /^[A-Za-z0-9_-]{1,128}$/;
  if (typeof value !== 'string' || !pattern.test(value)) invalid('invalid ' + kind);
  return value;
}

// Fail instead of silently losing unsupported BSON/JS values during JSON encoding.
export function jsonValue(value, depth = 0, event = false, document = false) {
  if (depth > 32) invalid('document nesting exceeds 32');
  if (value === null || typeof value === 'string' || typeof value === 'boolean') return value;
  if (typeof value === 'number' && Number.isFinite(value)) return value;
  if (value instanceof Date && Number.isFinite(value.valueOf())) return value.toISOString();
  if (Array.isArray(value)) return value.map(item => jsonValue(item, depth + 1, false, document));
  if (record(value)) {
    const result = {};
    for (const [key, item] of Object.entries(value)) {
      if (document && item === undefined) continue;
      const route = event && depth === 0 && key === '$url' && typeof item === 'string';
      if (['__proto__', 'prototype', 'constructor'].includes(key) || (key.startsWith('$') && !route)) invalid('invalid document key');
      Object.defineProperty(result, key, {value: jsonValue(item, depth + 1, false, document), enumerable: true});
    }
    return result;
  }
  invalid('only JSON document values are supported');
}

export function encode(value, maxBytes = 1048576, event = false) {
  const text = JSON.stringify(jsonValue(value,0,event));
  if (new TextEncoder().encode(text).length > maxBytes) invalid('JSON exceeds configured byte limit');
  return text;
}

// Full document writes omit absent optional properties. Filters and patches
// remain strict so undefined can never silently broaden a query.
export function fullDocument(data) {
  return jsonValue(data, 0, false, true);
}

export function encodeResult(value, limit) {
  // Apply normal JSON response semantics to domain objects, then validate
  // keys, nesting and the wire size before releasing a result.
  const text = JSON.stringify(value ?? null);
  if (text === undefined) invalid('invalid function result');
  return encode(JSON.parse(text), limit);
}
