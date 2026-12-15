import type {Context} from "../core/http.mts";
import {requireFields} from "../core/provider.mts";
import {parseResponse} from "../core/http.mts";
import {complete, recordId, records, relativeName} from "../core/records.mts";
import {acs3, query} from "../core/signing.mts";

export type Aliyun = {provider: "aliyun", zone: string, accessKeyId: string, accessKeySecret: string};

export function aliyun(cfg: Aliyun, ctx: Context) {
  requireFields(cfg, ["accessKeyId", "accessKeySecret"]);
  const zone = cfg.zone;
  const host = "alidns.aliyuncs.com";
  const {accessKeyId, accessKeySecret} = cfg;
  async function call(action: string, args: Record<string, string>) {
    const params = query({Format: "JSON", ...args});
    const headers = await acs3(accessKeyId, accessKeySecret, host, action, params, ctx.now(), ctx.nonce());
    const data = parseResponse(await ctx.send("https://" + host + "/?" + params, "POST", headers));
    if (data.Code || !data.RequestId) throw Error("AliDNS request failed");
    return data;
  }
  return records({
    async list(name) {
      const data = await call("DescribeDomainRecords", {DomainName: zone, SearchMode: "COMBINATION",
        RRKeyWord: relativeName(name, zone), TypeKeyWord: "TXT", PageSize: "100"});
      return complete(data.DomainRecords?.Record, data.TotalCount)
        .filter(r => r.RR.toLowerCase() === relativeName(name, zone) && r.Type === "TXT")
        .map(r => ({id: recordId(r.RecordId), value: r.Value}));
    },
    async add(name, value) {
      const data = await call("AddDomainRecord", {DomainName: zone, RR: relativeName(name, zone), Type: "TXT", Value: value});
      return recordId(data.RecordId);
    },
    async remove(id) { await call("DeleteDomainRecord", {RecordId: id}); },
  });
}
