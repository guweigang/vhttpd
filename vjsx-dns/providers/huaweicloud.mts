import type {Context} from "../core/http.mts";
import {parseResponse} from "../core/http.mts";
import {requireFields} from "../core/provider.mts";
import type {ProviderApi} from "../core/provider.mts";
import {complete, recordId} from "../core/records.mts";
import {huaweiSign, query} from "../core/signing.mts";

export type HuaweiCloud = {provider: "huaweicloud", zone: string, zoneId: string, projectId: string,
  accessKeyId: string, secretAccessKey: string};

export function huaweicloud(cfg: HuaweiCloud, ctx: Context): ProviderApi {
  requireFields(cfg, ["zoneId", "projectId", "accessKeyId", "secretAccessKey"]);
  const host = "dns.cn-north-4.myhuaweicloud.com";
  const base = "/v2/zones/" + recordId(cfg.zoneId) + "/recordsets";
  async function call(method: string, path: string, params = "", body = "") {
    const headers = await huaweiSign(cfg.accessKeyId, cfg.secretAccessKey, host, method, path,
      params, body, ctx.now(), cfg.projectId);
    const raw = await ctx.send("https://" + host + path + (params ? "?" + params : ""), method, headers, body);
    const data = parseResponse(raw);
    if (data.error_code || data.code || data.status === "ERROR") throw Error("Huawei DNS request failed");
    return data;
  }
  async function lookup(name: string) {
    const data = await call("GET", base, query({name: name + ".", type: "TXT", limit: "100"}));
    const sets = complete(data.recordsets, data.metadata?.total_count)
      .filter(r => r.type === "TXT" && r.name.toLowerCase().replace(/\.$/, "") === name);
    if (!sets.length) return;
    const set = sets[0];
    if (sets.length !== 1 || !Array.isArray(set.records) || (set.line && set.line !== "default"))
      throw Error("Unsupported Huawei DNS record set");
    return {id: recordId(set.id), values: set.records as string[], deleting: set.status === "PENDING_DELETE"};
  }
  return {
    async present(name, value) {
      const set = await lookup(name);
      if (set) {
        if (set.deleting) throw Error("Huawei DNS deletion still pending");
        if (set.values.includes(JSON.stringify(value))) return {created: false};
        // The API replaces whole sets without an atomic compare-and-swap.
        throw Error("Huawei DNS requires a dedicated TXT record set");
      }
      const data = await call("POST", base, "", JSON.stringify({name: name + ".", type: "TXT",
        ttl: 300, records: [JSON.stringify(value)]}));
      return {created: true, id: recordId(data.id)};
    },
    async cleanup(handle) {
      const set = await lookup(handle.name);
      if (!set) return;
      if (set.id !== handle.id || set.values.length !== 1 || set.values[0] !== JSON.stringify(handle.value))
        throw Error("Huawei DNS record changed since creation");
      if (!set.deleting) {
        const data = await call("DELETE", base + "/" + set.id);
        if (data.id !== set.id) throw Error("Huawei DNS deletion unconfirmed");
      }
      // DELETE is asynchronous. The next SAN may need to create the very same owner.
      for (let attempt = 0; attempt < 6; attempt++) {
        if (attempt) await new Promise(resolve => setTimeout(resolve, 1000));
        if ((await lookup(handle.name))?.id !== set.id) return;
      }
      throw Error("Huawei DNS deletion still pending");
    },
  };
}
