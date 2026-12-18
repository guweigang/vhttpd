import * as fs from "node:fs";
import { resolve, dirname } from "node:path";

import { createDNS, fromRuntime } from "./vjsx-dns/index.mts";
import appConfig from "./acme-config.mjs";
const acmeText = (value) => new TextEncoder().encode(value);
const acmeBytes = (value) => Uint8Array.from(value.match(/../g), (byte) => parseInt(byte, 16));
const acmeSigning = { name: "ECDSA", hash: "SHA-256" };
const acmeCurve = { name: "ECDSA", namedCurve: "P-256" };

function acmeJoin(...parts) {
  const result = new Uint8Array(parts.reduce((length, part) => length + part.length, 0));
  let offset = 0;
  for (const part of parts) {
    result.set(part, offset);
    offset += part.length;
  }
  return result;
}

function acmeDer(tag, ...parts) {
  const body = acmeJoin(...parts);
  const length = body.length < 128 ? [body.length] :
    body.length < 256 ? [0x81, body.length] : [0x82, body.length >> 8, body.length & 255];
  return acmeJoin(Uint8Array.from([tag, ...length]), body);
}

const acmeSeq = (...parts) => acmeDer(0x30, ...parts);
const acmeOid = (value) => acmeDer(0x06, acmeBytes(value));
const acmeBits = (bytes) => acmeDer(0x03, Uint8Array.of(0), bytes);
const acmeB64 = (value) => Buffer.from(value).toString("base64");
const acmeUrl64 = (value) => acmeB64(value).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
const acmeJson64 = (value) => acmeUrl64(acmeText(JSON.stringify(value)));

function acmeDerInt(value) {
  let offset = 0;
  while (offset < value.length - 1 && value[offset] === 0) offset++;
  const bytes = value.slice(offset);
  return acmeDer(0x02, bytes[0] & 128 ? acmeJoin(Uint8Array.of(0), bytes) : bytes);
}

async function acmeCsr(domains, keys, spki) {
  const subject = acmeSeq(acmeDer(0x31, acmeSeq(acmeOid("550403"), acmeDer(0x0c, acmeText(domains[0])))));
  const san = acmeSeq(acmeOid("551d11"), acmeDer(0x04, acmeSeq(...domains.map(domain => acmeDer(0x82, acmeText(domain))))));
  const attributes = acmeDer(0xa0, acmeSeq(acmeOid("2a864886f70d01090e"), acmeDer(0x31, acmeSeq(san))));
  const request = acmeSeq(acmeDer(0x02, Uint8Array.of(0)), subject, spki, attributes);
  const signature = new Uint8Array(await crypto.subtle.sign(acmeSigning, keys.privateKey, request));
  if (signature.length !== 64) throw new Error("invalid Web Crypto ES256 signature size");
  const derSignature = acmeSeq(acmeDerInt(signature.slice(0, 32)), acmeDerInt(signature.slice(32)));
  return acmeUrl64(acmeSeq(request, acmeSeq(acmeOid("2a8648ce3d040302")), acmeBits(derSignature)));
}

function acmeRead(bytes, cursor) {
  const start = cursor.offset;
  if (start + 2 > bytes.length) throw new Error("truncated certificate DER");
  const tag = bytes[cursor.offset++];
  let length = bytes[cursor.offset++];
  if (length & 128) {
    const width = length & 127;
    if (width < 1 || width > 3 || cursor.offset + width > bytes.length) throw new Error("invalid certificate DER length");
    length = 0;
    for (let i = 0; i < width; i++) length = length * 256 + bytes[cursor.offset++];
  }
  const end = cursor.offset + length;
  if (end > bytes.length) throw new Error("truncated certificate DER value");
  const body = bytes.slice(cursor.offset, end);
  cursor.offset = end;
  return { tag, body, encoded: bytes.slice(start, end) };
}

function acmeItems(bytes) {
  const cursor = { offset: 0 };
  const items = [];
  while (cursor.offset < bytes.length) items.push(acmeRead(bytes, cursor));
  return items;
}

function acmeTime(item) {
  const text = new TextDecoder().decode(item.body);
  const width = item.tag === 0x17 ? 2 : 4;
  if (![0x17, 0x18].includes(item.tag) || text.length !== width + 11 || !/^\d+Z$/.test(text)) {
    throw new Error("unsupported X.509 validity time");
  }
  let year = Number(text.slice(0, width));
  if (width === 2) year += year < 50 ? 2000 : 1900;
  const part = (offset) => Number(text.slice(width + offset, width + offset + 2));
  const [month, day, hour, minute, second] = [part(0), part(2), part(4), part(6), part(8)];
  const date = new Date(Date.UTC(year, month - 1, day, hour, minute, second));
  if (date.getUTCFullYear() !== year || date.getUTCMonth() !== month - 1 || date.getUTCDate() !== day ||
      date.getUTCHours() !== hour || date.getUTCMinutes() !== minute || date.getUTCSeconds() !== second) {
    throw new Error("invalid X.509 validity time");
  }
  return date.getTime() / 1000;
}

const acmeCertificateInfo = (pem, domains, expectedSpki) => {
  const leaf = pem.match(/-----BEGIN CERTIFICATE-----([\s\S]+?)-----END CERTIFICATE-----/);
  if (!leaf) throw new Error("certificate chain does not contain a leaf");
  const certificate = acmeItems(Buffer.from(leaf[1].replace(/\s/g, ""), "base64"));
  const fields = acmeItems(acmeItems(certificate[0].body)[0].body);
  if (fields[0].tag === 0xa0) fields.shift();
  const validity = acmeItems(fields[3].body);
  if (expectedSpki && acmeB64(fields[5].encoded) !== expectedSpki) throw new Error("certificate public key differs from CSR");
  const wrappedExtensions = fields.find((field) => field.tag === 0xa3);
  const extensions = wrappedExtensions ? acmeItems(acmeItems(wrappedExtensions.body)[0].body) : [];
  const san = extensions.map((extension) => acmeItems(extension.body)).find(
    (extension) => acmeB64(extension[0].body) === "VR0R",
  );
  const names = san ? acmeItems(acmeItems(san[san.length - 1].body)[0].body) : [];
  const sans = new Set(names.filter(item => item.tag === 0x82)
    .map(item => new TextDecoder().decode(item.body).toLowerCase()));
  for (const domain of domains) {
    if (!sans.has(domain)) throw new Error("certificate SAN missing " + domain);
  }
  return { not_before: acmeTime(validity[0]), not_after: acmeTime(validity[1]) };
};

async function acmeIssue(options, savedAccount, { request, saveAccount, challengeValue, dnsChallenge }) {
  const expect = (response, step) => {
    if (response.status >= 200 && response.status < 300) return response;
    let problem = "";
    try { problem = JSON.parse(response.body).type || ""; } catch {}
    throw new Error("ACME " + step + " failed: HTTP " + response.status + " " + problem);
  };
  const directory = JSON.parse(expect(await request("GET", options.directory), "directory").body);
  let account = savedAccount ? JSON.parse(savedAccount) : null;
  if (account && account.directory !== options.directory) throw new Error("saved ACME account uses a different directory");
  if (!account) {
    const keys = await crypto.subtle.generateKey(acmeCurve, true, ["sign", "verify"]);
    account = { directory: options.directory, key: await crypto.subtle.exportKey("jwk", keys.privateKey), kid: "" };
    saveAccount(JSON.stringify(account));
  }
  const key = await crypto.subtle.importKey("jwk", account.key, acmeCurve, false, ["sign"]);
  const { crv, kty, x, y } = account.key;
  const jwk = { crv, kty, x, y };
  let nonce;
  const post = async (url, payload, step, useJwk = false) => {
    if (typeof url !== "string" || !url) throw new Error("missing ACME URL for " + step);
    for (let retry = 0; retry < 3; retry++) {
      if (!nonce) nonce = expect(await request("HEAD", directory.newNonce), "nonce").nonce;
      if (!nonce) throw new Error("ACME response has no replay nonce");
      const protectedHeader = { alg: "ES256", nonce, url, ...(useJwk ? { jwk } : { kid: account.kid }) };
      const protectedValue = acmeJson64(protectedHeader);
      const payloadValue = payload === null ? "" : acmeJson64(payload);
      const signature = new Uint8Array(await crypto.subtle.sign(acmeSigning, key, acmeText(protectedValue + "." + payloadValue)));
      if (signature.length !== 64) throw new Error("invalid Web Crypto ES256 signature size");
      const response = await request("POST", url, JSON.stringify({
        protected: protectedValue, payload: payloadValue, signature: acmeUrl64(signature),
      }));
      nonce = response.nonce;
      if (response.status === 400 && response.body.includes("urn:ietf:params:acme:error:badNonce")) continue;
      return expect(response, step);
    }
    throw new Error("ACME rejected three replay nonces");
  };
  const poll = async (url, step, complete) => {
    const deadline = Date.now() + 90000;
    while (Date.now() < deadline) {
      const response = await post(url, null, step);
      const value = JSON.parse(response.body);
      if (complete(value.status)) return value;
      if (!["pending", "processing", "ready"].includes(value.status)) {
        throw new Error("ACME " + step + " reached status " + value.status);
      }
      const seconds = /^\d+$/.test(response.retry_after) ? Number(response.retry_after) :
        (Date.parse(response.retry_after) - Date.now()) / 1000;
      await sleep(Math.min(30000, Math.max(1000, (Number.isFinite(seconds) ? seconds : 1) * 1000)));
    }
    throw new Error("ACME " + step + " polling timed out");
  };

  if (!account.kid) {
    const payload = { termsOfServiceAgreed: true };
    if (options.email) payload.contact = ["mailto:" + options.email];
    const response = await post(directory.newAccount, payload, "new account", true);
    if (!response.location) throw new Error("new ACME account has no Location");
    account.kid = response.location;
    saveAccount(JSON.stringify(account));
  }
  const orderReply = await post(directory.newOrder, {
    identifiers: options.domains.map(value => ({ type: "dns", value })),
  }, "new order");
  const order = JSON.parse(orderReply.body);
  if (!Array.isArray(order.authorizations) || order.authorizations.length !== options.domains.length) {
    throw new Error("expected one ACME authorization per identifier");
  }
  // Both authorizations use the same base name. The wildcard flag distinguishes
  // them, and the CA may return them in either order or reuse a valid one.
  const remaining = new Set(options.domains);
  const pending = [];
  for (const url of order.authorizations) {
    const authorization = JSON.parse((await post(url, null, "authorization")).body);
    const identifier = authorization.identifier?.value;
    const wildcard = authorization.wildcard ?? false;
    if (authorization.identifier?.type !== "dns" || typeof identifier !== "string" ||
        identifier.includes("*") || typeof wildcard !== "boolean" ||
        !remaining.delete(wildcard ? "*." + identifier : identifier)) {
      throw new Error("unexpected or duplicate ACME authorization identifier");
    }
    if (authorization.status === "valid") continue;
    if (authorization.status !== "pending") throw new Error("ACME authorization is not pending");
    const challenge = authorization.challenges.find((item) => item.type === challengeType);
    if (!challenge || typeof challenge.token !== "string" || !/^[A-Za-z0-9_-]{1,256}$/.test(challenge.token)) {
      throw new Error("no usable " + challengeType + " challenge");
    }
    pending.push({url, identifier, challenge});
  }
  // Complete challenges serially so each TXT value has its own cleanup lifetime.
  const thumbprint = acmeUrl64(await crypto.subtle.digest("SHA-256", acmeText(JSON.stringify(jwk))));
  for (const {url, identifier, challenge} of pending) {
    const keyAuthorization = challenge.token + "." + thumbprint;
    const validate = async () => {
      await post(challenge.url, {}, challengeType);
      await poll(url, "authorization", (status) => status === "valid");
    };
    if (challengeType === "dns-01") {
      const value = acmeUrl64(await crypto.subtle.digest("SHA-256", acmeText(keyAuthorization)));
      await dnsChallenge("_acme-challenge." + identifier, value, validate);
    } else {
      challengeValue(challenge.token, keyAuthorization);
      try { await validate(); } finally { challengeValue("", ""); }
    }
  }
  const ready = await poll(orderReply.location, "order readiness", (status) => status === "ready");
  const tlsKeys = await crypto.subtle.generateKey(acmeCurve, true, ["sign", "verify"]);
  const spki = new Uint8Array(await crypto.subtle.exportKey("spki", tlsKeys.publicKey));
  const csr = await acmeCsr(options.domains, tlsKeys, spki);
  await post(ready.finalize, { csr }, "finalize");
  const valid = await poll(orderReply.location, "certificate issuance", (status) => status === "valid");
  const chain = (await post(valid.certificate, null, "download certificate")).body;
  const dates = acmeCertificateInfo(chain, options.domains, acmeB64(spki));
  if (dates.not_after <= Date.now() / 1000 || dates.not_after <= dates.not_before) {
    throw new Error("issued certificate has invalid expiry");
  }
  const privateKey = acmeB64(await crypto.subtle.exportKey("pkcs8", tlsKeys.privateKey));
  const pem = chain.trim() + "\n-----BEGIN PRIVATE KEY-----\n" +
    privateKey.match(/.{1,64}/g).join("\n") + "\n-----END PRIVATE KEY-----\n";
  return { pem, ...dates };
}


const challengePrefix = "/.well-known/acme-challenge/";
const readyPath = challengePrefix + "__vhttpd_ready";
const sleep = (ms: number) => new Promise<void>(resolve => setTimeout(resolve, ms));
const directory = appConfig.directory || "https://acme-staging-v02.api.letsencrypt.org/directory";
const interval = Number(appConfig.interval_seconds || 5);
const renewBefore = Number(appConfig.renew_before_seconds || 30 * 86400);

const challengeType = appConfig.challenge || "http-01";
const dnsMode = challengeType === "dns-01";
const propagationSeconds = Number(appConfig.dns_propagation_timeout_seconds || 120);

function settings(runtime) {
  if (!runtime.moduleRoot || !appConfig.state_dir || !appConfig.listener ||
      (!dnsMode && (challengeType !== "http-01" || !appConfig.http_origin)) ||
      (dnsMode && (!appConfig.dns_provider || !appConfig.dns_zone ||
        !Number.isSafeInteger(propagationSeconds) || propagationSeconds < 1 || propagationSeconds > 900)) ||
      !Number.isSafeInteger(interval) || interval < 1 ||
      !Number.isSafeInteger(renewBefore) || renewBefore < 1) {
    throw new Error("invalid ACME application settings");
  }
  const readiness = dnsMode ? null : new URL(appConfig.http_origin);
  const resolver = dnsMode ? new URL(appConfig.dns_resolver_url || "https://cloudflare-dns.com/dns-query") : null;
  const ca = new URL(directory);
  if ((readiness && (readiness.protocol !== "http:" || readiness.username || readiness.password)) ||
      (resolver && (resolver.protocol !== "https:" || resolver.username || resolver.password || resolver.search || resolver.hash)) ||
      ca.username || ca.password || (ca.protocol !== "https:" &&
      !(ca.protocol === "http:" && ["localhost", "127.0.0.1", "[::1]"].includes(ca.hostname)))) {
    throw new Error("invalid ACME directory, DNS resolver or HTTP listener origin");
  }
  const state = resolve(runtime.moduleRoot, appConfig.state_dir);
  const configured = runtime.tls.targets(appConfig.listener);
  const targets = [];
  for (const [hostname, files] of Object.entries(configured)) {
    if (files.cert !== files.key) throw new Error("ACME requires a combined PEM per certificate");
    const domains = files.hosts || [hostname];
    if (domains[0] !== hostname) continue;
    if (domains.length > 1 && !dnsMode) throw new Error("combined ACME certificates require dns-01");
    targets.push({domains, bundle: files.cert, hostname});
  }
  if (!Object.keys(configured).length) {
    targets.push({domains: [(appConfig.domain || "").toLowerCase()], bundle: resolve(state, "tls.pem"), hostname: ""});
  }
  const bundles = new Set();
  const account = resolve(state, "account.json");
  const pending = resolve(state, "dns-cleanup.json");
  for (const target of targets) {
    for (const domain of target.domains) {
      const wildcard = domain.startsWith("*.");
      if (wildcard && !dnsMode) throw new Error("wildcard certificates require dns-01");
      const base = wildcard ? domain.slice(2) : domain;
      if (domain.length > 253 || !/^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(base)) {
        throw new Error("invalid ACME domain: " + domain);
      }
    }
    target.bundle = resolve(target.bundle);
    if (bundles.has(target.bundle) || target.bundle === account || (dnsMode && target.bundle === pending)) {
      throw new Error("each ACME certificate block needs its own PEM file");
    }
    bundles.add(target.bundle);
  }
  return { readiness: readiness ? readiness.origin + readyPath : "", ca: ca.origin, state, account, targets,
    resolver: resolver?.href, pending };
}

async function checkPrivateDirectory(path: string) {
  const stat = await fs.lstat(path);
  if (!stat.isDirectory() || stat.isSymbolicLink() || (stat.mode & 0o077)) {
    throw new Error("ACME state_dir must be a private directory (mode 0700)");
  }
}

function privateWrite(path: string, text: string) {
  const suffix = Array.from(crypto.getRandomValues(new Uint8Array(16)), byte => byte.toString(16).padStart(2, "0")).join("");
  const temporary = path + "." + suffix;
  const fd = fs.openSync(temporary, "wx", 0o600);
  try {
    try {
      const bytes = acmeText(text);
      if (fs.writeSync(fd, bytes) !== bytes.length) throw new Error("incomplete ACME state write");
      fs.fsyncSync(fd);
    } finally {
      fs.closeSync(fd);
    }
    fs.renameSync(temporary, path);
    const parent = fs.openSync(dirname(path), "r");
    try { fs.fsyncSync(parent); } finally { fs.closeSync(parent); }
  } finally {
    if (fs.existsSync(temporary)) fs.rmSync(temporary);
  }
}

async function readPrivate(path: string) {
  if (!fs.existsSync(path)) return "";
  const stat = await fs.lstat(path);
  if (!stat.isFile() || stat.isSymbolicLink() || (stat.mode & 0o077)) {
    throw new Error("ACME state files must be private regular files (mode 0600)");
  }
  return fs.readFileSync(path, "utf8");
}

function dnsProvider(runtime) {
  const credentials = runtime.credentials("dns");
  if (!credentials) throw new Error("DNS credential profile missing, unsafe or incompatible");
  const resources = JSON.parse(appConfig.dns_resources || "{}");
  if (appConfig.dns_provider === "namecheap") resources.exclusiveZone = resources.exclusiveZone === "true";
  return createDNS({...credentials, ...resources, zone:appConfig.dns_zone, provider:appConfig.dns_provider}, fromRuntime(runtime));
}

async function waitForTxt(runtime, resolver, name, value) {
  const url = resolver + "?name=" + encodeURIComponent(name) + "&type=TXT";
  const deadline = Date.now() + propagationSeconds * 1000;
  while (Date.now() < deadline) {
    const reply = await runtime.httpFetch({url, redirect: "manual", timeoutMs: Math.min(5000, deadline - Date.now()),
      headers: {accept: "application/dns-json", "cache-control": "no-cache"}});
    if (reply?.ok && reply.status === 200) {
      let result;
      try { result = JSON.parse(reply.body); } catch { throw new Error("invalid DNS resolver response"); }
      // A delegated CNAME may return a different owner. Follow only aliases for this query.
      const answers = result.Answer || [];
      const normalized = (s) => String(s).toLowerCase().replace(/\.$/, "");
      let owner = name;
      for (let i = 0; result.Status === 0 && i < 10; i++) {
        if (answers.some(r => r.type === 16 && normalized(r.name) === owner &&
            (r.data === value || r.data === JSON.stringify(value)))) return;
        const alias = answers.find(r => r.type === 5 && normalized(r.name) === owner);
        if (!alias) break;
        owner = normalized(alias.data);
      }
    }
    if (Date.now() < deadline) await sleep(Math.min(2000, deadline - Date.now()));
  }
  throw new Error("DNS-01 propagation timed out for " + name);
}

async function cleanupDns(dns, path, handle) {
  await dns.cleanup(handle);
  if (fs.existsSync(path)) fs.rmSync(path);
}

async function validateDns(runtime, opts, dns, name, value, validate) {
  if (fs.existsSync(opts.pending)) throw new Error("previous DNS cleanup still pending");
  const handle = await dns.present(name, value);
  const owned = handle.created && handle.lifecycle !== "rolling";
  try {
    if (owned) privateWrite(opts.pending, JSON.stringify(handle));
    await waitForTxt(runtime, opts.resolver, name, value);
    await validate();
  } finally {
    if (owned) {
      try { await cleanupDns(dns, opts.pending, handle); }
      catch (error) { runtime.error("[acme] DNS cleanup pending", name, String(error)); }
    }
  }
}

export function app_startup(runtime) {
  settings(runtime);
  runtime.schedule("renew", interval, "renew");
}

export function http(ctx) {
  ctx.setHeader("cache-control", "no-store");
  if (ctx.method !== "GET" || !ctx.path.startsWith(challengePrefix)) {
    return ctx.text("not found", 404);
  }
  if (ctx.path === readyPath) return ctx.text("ready", 200);
  const token = ctx.path.slice(challengePrefix.length);
  const host = (ctx.headers.host || ctx.host || "").toLowerCase().split(":")[0];
  const key = ctx.runtime.sessionStore("acme:" + host).get("challenge", null);
  if (!key || key.token !== token) return ctx.text("not found", 404);
  return ctx.text(key.value, 200);
}

async function renewCertificate(runtime, opts, {domains, bundle, hostname}) {
  const domain = domains.join(",");
  const store = runtime.sessionStore("acme:" + domain);
  if (Date.now() < store.get("retry_at", 0)) return;
  try {
    await checkPrivateDirectory(dirname(bundle));
    const previous = await readPrivate(bundle);
    let dates;
    try { if (previous) dates = acmeCertificateInfo(previous, domains, ""); } catch {}
    const now = Date.now() / 1000;
    if (dates && dates.not_before <= now && now < dates.not_after) {
      if (!store.get("activated", false)) {
        try {
          runtime.tls.activate(appConfig.listener, hostname);
          store.set("activated", true);
        } catch (error) {
          runtime.error("[acme] could not activate saved certificate", String(error));
          // DNS jobs can start before the HTTPS listener finishes warming up.
          // Retry the binding on the next tick instead of placing another order.
          if (String(error).includes("tls_listener_activation_timeout")) return;
        }
      }
      const window = Math.min(renewBefore, (dates.not_after - dates.not_before) / 3);
      if (store.get("activated", false) && now < dates.not_after - window) return;
    }
    // A stale handle must not block activation of a saved certificate above.
    if (dnsMode && fs.existsSync(opts.pending)) return;
    const dns = dnsMode ? dnsProvider(runtime) : null;
    const request = async (method, url, body = "") => {
      if (new URL(url).origin !== opts.ca) throw new Error("ACME request left the configured directory origin");
      const result = await runtime.httpFetch({
        method, url, body, redirect: "manual", timeoutMs: 12000,
        headers: method === "POST" ? {"content-type": "application/jose+json"} : {},
      });
      if (!result?.ok) throw new Error("ACME transport failed: " + result?.error);
      return {status: result.status, body: result.body, nonce: result.headers["replay-nonce"],
        location: result.headers.location, retry_after: result.headers["retry-after"] || ""};
    };
    const issued = await acmeIssue({directory, domains, email: appConfig.email}, await readPrivate(opts.account), {
      request,
      dnsChallenge: (name, value, validate) => validateDns(runtime, opts, dns, name, value, validate),
      saveAccount: text => privateWrite(opts.account, text),
      challengeValue(token, value) {
        if (token) store.set("challenge", {token, value}, {ttlMs: 120000});
        else store.delete("challenge");
      }
    });
    try {
      privateWrite(bundle, issued.pem);
      runtime.tls.activate(appConfig.listener, hostname);
    } catch (error) {
      try {
        if (previous) privateWrite(bundle, previous);
        else if (fs.existsSync(bundle)) fs.rmSync(bundle);
      } catch (rollback) {
        throw new Error("certificate installation failed: " + String(error) +
          "; rollback failed: " + String(rollback));
      }
      throw error;
    }
    store.set("activated", true);
    store.delete("retry_at");
    store.delete("retry_delay");
    runtime.log("[acme] installed certificate for", domain, "expires at", issued.not_after);
  } catch (error) {
    const delay = Math.min(store.get("retry_delay", 15) * 2, 3600);
    store.set("retry_delay", delay);
    store.set("retry_at", Date.now() + delay * 1000);
    runtime.error("[acme]", String(error));
  }
}

export const jobs = {
  async renew(runtime) {
    const opts = settings(runtime);
    if (opts.readiness) {
      const ready = await runtime.httpFetch({url: opts.readiness, redirect: "manual", timeoutMs: 2000});
      if (ready?.status !== 200 || ready.body !== "ready") return;
    }
    await checkPrivateDirectory(opts.state);
    // The scheduler serializes this job. Never overwrite a previous cleanup handle.
    if (dnsMode && fs.existsSync(opts.pending)) {
      try {
        const handle = JSON.parse(await readPrivate(opts.pending));
        await cleanupDns(dnsProvider(runtime), opts.pending, handle);
      } catch {
        runtime.error("[acme] DNS cleanup still pending, check credentials and dns-cleanup.json");
      }
    }
    // Startup jobs can run while other engines are still warming up.
    if (dnsMode && !runtime.tls.canActivate(appConfig.listener)) return;
    for (const target of opts.targets) await renewCertificate(runtime, opts, target);
  }
};
