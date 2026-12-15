import type {Context} from "../core/http.mts";
import {parseResponse} from "../core/http.mts";
import {requireFields} from "../core/provider.mts";
import type {ProviderApi} from "../core/provider.mts";
import {recordId, relativeName} from "../core/records.mts";
import {bceSign, query} from "../core/signing.mts";

export type BaiduCloud = {provider: "baiducloud", zone: string, accessKeyId: string, secretAccessKey: string};

export function baiducloud(cfg: BaiduCloud, ctx: Context): ProviderApi {
  requireFields(cfg, ["accessKeyId", "secretAccessKey"]);
  const host = "dns.baidubce.com";
  const base = "/v1/dns/zone/" + cfg.zone + "/record";
  async function call(method: string, path: string, params = "", body = "") {
    const headers = await bceSign(cfg.accessKeyId, cfg.secretAccessKey, host, method, path, params, body, ctx.now());
    const raw = await ctx.send("https://" + host + path + (params ? "?" + params : ""), method, headers, body);
    const data = raw ? parseResponse(raw) : {};
    if (data.code) throw Error("Baidu DNS request failed");
    return data;
  }
  async function find(name: string, value: string) {
    const rr = relativeName(name, cfg.zone);
    const data = await call("GET", base, query({rr}));
    if (data.isTruncated !== false || !Array.isArray(data.records)) throw Error("Incomplete DNS record list");
    return data.records.filter((r: {rr: string, type: string, value: string}) =>
      r.type === "TXT" && r.rr.toLowerCase() === rr && r.value === value)
      .map((r: {id: string}) => recordId(r.id));
  }
  return {
    async present(name, value) {
      if ((await find(name, value)).length) return {created: false};
      const data = await call("POST", base, "", JSON.stringify({rr: relativeName(name, cfg.zone),
        type: "TXT", value, ttl: 300, line: "default"}));
      // The DNS API may return an empty body. Persist the challenge before resolving its ID at cleanup.
      return data.id == null ? {created: true} : {created: true, id: recordId(data.id)};
    },
    async cleanup(handle) {
      const ids = await find(handle.name, handle.value);
      if (!ids.length) return;
      if (ids.length !== 1 || (handle.id && ids[0] !== handle.id)) throw Error("Baidu DNS record changed since creation");
      await call("DELETE", base + "/" + ids[0]);
    },
  };
}
