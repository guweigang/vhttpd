import type {Context} from "../core/http.mts";
import {parseResponse} from "../core/http.mts";
import {requireFields} from "../core/provider.mts";
import {complete, recordId, records, relativeName} from "../core/records.mts";
import {query, volcSign} from "../core/signing.mts";

export type Volcengine = {provider: "volcengine", zone: string, zoneId: string,
  accessKeyId: string, secretAccessKey: string};

export function volcengine(cfg: Volcengine, ctx: Context) {
  requireFields(cfg, ["zoneId", "accessKeyId", "secretAccessKey"]);
  const ZID = Number(cfg.zoneId);
  if (!/^[1-9]\d*$/.test(cfg.zoneId) || !Number.isSafeInteger(ZID)) throw Error("Invalid Volcengine ZID");
  const host = "dns.volcengineapi.com";
  async function call(action: string, args: object) {
    const params = query({Action: action, Version: "2018-08-01"});
    const body = JSON.stringify(args);
    const headers = await volcSign(cfg.accessKeyId, cfg.secretAccessKey, host, params, body, ctx.now());
    const data = parseResponse(await ctx.send("https://" + host + "/?" + params, "POST", headers, body));
    if (!data.ResponseMetadata?.RequestId || data.ResponseMetadata.Error) throw Error("Volcengine DNS request failed");
    return data.Result;
  }
  return records({
    async list(name) {
      const Host = relativeName(name, cfg.zone);
      const data = await call("ListRecords", {ZID, Host, Type: "TXT", SearchMode: "exact", PageSize: 100});
      return complete(data.Records ?? [], data.TotalCount)
        .filter(r => r.Host.toLowerCase() === Host && r.Type === "TXT")
        .map(r => ({id: recordId(r.RecordID), value: r.Value}));
    },
    async add(name, value) {
      const data = await call("CreateRecord", {ZID, Host: relativeName(name, cfg.zone), Type: "TXT", Value: value});
      return recordId(data.RecordID);
    },
    async remove(id) { await call("DeleteRecord", {RecordID: id}); },
  });
}
