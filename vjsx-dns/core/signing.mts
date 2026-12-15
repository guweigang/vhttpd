// Canonical requests use the wire payload verbatim. Intermediate HMAC keys stay binary.
const bytes = (s: string) => new TextEncoder().encode(s);
const hex = (b: ArrayBuffer) => Array.from(new Uint8Array(b), n => n.toString(16).padStart(2, "0")).join("");
const hash = async (s: string) => hex(await crypto.subtle.digest("SHA-256", bytes(s)));

async function hmac(key: string | ArrayBuffer, message: string) {
  const raw = typeof key === "string" ? bytes(key) : key;
  const k = await crypto.subtle.importKey("raw", raw, {name: "HMAC", hash: "SHA-256"}, false, ["sign"]);
  return crypto.subtle.sign("HMAC", k, bytes(message));
}

async function derive(key: string, steps: string[]) {
  let result: string | ArrayBuffer = key;
  for (const step of steps) result = await hmac(result, step);
  return result;
}

export type HeadersMap = Record<string, string>;

export function query(params: HeadersMap) {
  const encode = (s: string) => encodeURIComponent(s).replace(/[!'()*]/g,
    c => "%" + c.charCodeAt(0).toString(16).toUpperCase());
  return Object.keys(params).sort().map(k => encode(k) + "=" + encode(params[k])).join("&");
}

function canonical(host: string, headers: HeadersMap) {
  const values: HeadersMap = {host, ...headers};
  const keys = Object.keys(values).sort();
  return [keys.map(k => k + ":" + values[k] + "\n").join(""), keys.join(";")];
}

export async function acs3(keyId: string, secret: string, host: string, action: string,
                           params: string, now: Date, nonce: string, version = "2015-01-09", method = "POST") {
  const payload = await hash("");
  const headers: HeadersMap = {
    "x-acs-action": action, "x-acs-version": version,
    "x-acs-date": now.toISOString().slice(0, 19) + "Z",
    "x-acs-signature-nonce": nonce, "x-acs-content-sha256": payload,
  };
  const [lines, signed] = canonical(host, headers);
  const digest = await hash([method, "/", params, lines, signed, payload].join("\n"));
  const signature = hex(await hmac(secret, "ACS3-HMAC-SHA256\n" + digest));
  headers.authorization = "ACS3-HMAC-SHA256 Credential=" + keyId + ",SignedHeaders=" + signed + ",Signature=" + signature;
  return headers;
}

export async function tc3(keyId: string, secret: string, host: string, action: string,
                          body: string, now: Date) {
  const day = now.toISOString().slice(0, 10);
  const epoch = String(Math.floor(now.getTime() / 1000));
  const headers: HeadersMap = {"content-type": "application/json; charset=utf-8"};
  const [lines, signed] = canonical(host, headers);
  const digest = await hash(["POST", "/", "", lines, signed, await hash(body)].join("\n"));
  const scope = day + "/dnspod/tc3_request";
  const key = await derive("TC3" + secret, scope.split("/"));
  const signature = hex(await hmac(key, ["TC3-HMAC-SHA256", epoch, scope, digest].join("\n")));
  return {...headers, "x-tc-timestamp": epoch, "x-tc-action": action, "x-tc-version": "2021-03-23",
    authorization: "TC3-HMAC-SHA256 Credential=" + keyId + "/" + scope + ", SignedHeaders=" + signed + ", Signature=" + signature};
}

export async function sigv4(keyId: string, secret: string, host: string, path: string,
                            params: string, body: string, now: Date, token?: string) {
  const date = now.toISOString().replace(/[-:]/g, "").slice(0, 15) + "Z";
  const headers: HeadersMap = {"x-amz-date": date};
  if (token) headers["x-amz-security-token"] = token;
  if (body) headers["content-type"] = "application/xml";
  const [lines, signed] = canonical(host, headers);
  const digest = await hash([body ? "POST" : "GET", path, params, lines, signed, await hash(body)].join("\n"));
  const scope = date.slice(0, 8) + "/us-east-1/route53/aws4_request";
  const key = await derive("AWS4" + secret, scope.split("/"));
  const signature = hex(await hmac(key, ["AWS4-HMAC-SHA256", date, scope, digest].join("\n")));
  headers.authorization = "AWS4-HMAC-SHA256 Credential=" + keyId + "/" + scope + ", SignedHeaders=" + signed + ", Signature=" + signature;
  return headers;
}

export async function volcSign(keyId: string, secret: string, host: string, params: string,
                               body: string, now: Date) {
  const date = now.toISOString().replace(/[-:]/g, "").slice(0, 15) + "Z";
  const payload = await hash(body);
  const headers: HeadersMap = {"content-type": "application/json", "x-date": date, "x-content-sha256": payload};
  const [lines, signed] = canonical(host, headers);
  const digest = await hash(["POST", "/", params, lines, signed, payload].join("\n"));
  const scope = date.slice(0, 8) + "/cn-beijing/dns/request";
  const key = await derive(secret, scope.split("/"));
  const signature = hex(await hmac(key, ["HMAC-SHA256", date, scope, digest].join("\n")));
  headers.authorization = "HMAC-SHA256 Credential=" + keyId + "/" + scope + ", SignedHeaders=" + signed + ", Signature=" + signature;
  return headers;
}

export async function huaweiSign(keyId: string, secret: string, host: string, method: string,
                                path: string, params: string, body: string, now: Date, project: string) {
  const date = now.toISOString().replace(/[-:]/g, "").slice(0, 15) + "Z";
  const headers: HeadersMap = {"content-type": "application/json", "x-sdk-date": date, "x-project-id": project};
  const [lines, signed] = canonical(host, headers);
  // Huawei canonical URIs end with a slash, including for paths sent without it.
  const digest = await hash([method, path + "/", params, lines, signed, await hash(body)].join("\n"));
  const signature = hex(await hmac(secret, ["SDK-HMAC-SHA256", date, digest].join("\n")));
  headers.authorization = "SDK-HMAC-SHA256 Access=" + keyId + ", SignedHeaders=" + signed + ", Signature=" + signature;
  return headers;
}

export async function bceSign(keyId: string, secret: string, host: string, method: string,
                              path: string, params: string, body: string, now: Date) {
  const date = now.toISOString().slice(0, 19) + "Z";
  const prefix = "bce-auth-v1/" + keyId + "/" + date + "/1800";
  const headers: HeadersMap = {"content-type": "application/json", "x-bce-date": date,
    "x-bce-content-sha256": await hash(body)};
  const values: HeadersMap = {host, ...headers};
  const keys = Object.keys(values).sort();
  const lines = keys.map(k => k + ":" + encodeURIComponent(values[k])).join("\n");
  // BCE uses the hex string of the first HMAC as the next key.
  const key = hex(await hmac(secret, prefix));
  const signature = hex(await hmac(key, [method, path, params, lines].join("\n")));
  headers.authorization = prefix + "/" + keys.join(";") + "/" + signature;
  return headers;
}

export async function dynadotSignature(key: string, secret: string, path: string, body: string) {
  const mac = await hmac(secret, [key, path, "", body].join("\n"));
  return btoa(String.fromCharCode(...new Uint8Array(mac)));
}

export async function ovhSignature(secret: string, consumer: string, method: string, url: string,
                                   body: string, timestamp: string) {
  const message = [secret, consumer, method, url, body, timestamp].join("+");
  return "$1$" + hex(await crypto.subtle.digest("SHA-1", bytes(message)));
}
