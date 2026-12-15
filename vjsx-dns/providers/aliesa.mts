import type {Context} from "../core/http.mts";
import {parseResponse} from "../core/http.mts";
import {requireFields} from "../core/provider.mts";
import {complete, recordId, records} from "../core/records.mts";
import {acs3, query} from "../core/signing.mts";

export type AliESA = {provider: "aliesa", zone: string, siteId: string, accessKeyId: string,
  accessKeySecret: string, region?: "cn-hangzhou" | "ap-southeast-1"};

export function aliesa(cfg: AliESA, ctx: Context) {
  requireFields(cfg, ["siteId", "accessKeyId", "accessKeySecret"]);
  const region = cfg.region ?? "cn-hangzhou";
  if (!["cn-hangzhou", "ap-southeast-1"].includes(region) || !/^[1-9]\d*$/.test(cfg.siteId))
    throw Error("Invalid ESA site or region");
  const host = "esa." + region + ".aliyuncs.com";
  async function call(action: string, args: Record<string, string>) {
    const method = action === "ListRecords" ? "GET" : "POST";
    const params = query(args);
    const headers = await acs3(cfg.accessKeyId, cfg.accessKeySecret, host, action, params,
      ctx.now(), ctx.nonce(), "2024-09-10", method);
    const data = parseResponse(await ctx.send("https://" + host + "/?" + params, method, headers));
    if (data.Code || !data.RequestId) throw Error("ESA request failed");
    return data;
  }
  return records({
    async list(name) {
      const data = await call("ListRecords", {SiteId: cfg.siteId, RecordName: name, Type: "TXT", PageSize: "100"});
      return complete(data.Records ?? [], data.TotalCount)
        .filter(r => r.RecordName.toLowerCase() === name && r.Type === "TXT")
        .map(r => ({id: recordId(r.RecordId), value: r.Data.Value ?? r.Data.value}));
    },
    async add(name, value) {
      const data = await call("CreateRecord", {SiteId: cfg.siteId, RecordName: name, Type: "TXT",
        Ttl: "300", Data: JSON.stringify({Value: value})});
      return recordId(data.RecordId);
    },
    async remove(id) { await call("DeleteRecord", {RecordId: id}); },
  });
}
