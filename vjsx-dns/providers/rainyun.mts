import type {Context} from "../core/http.mts";
import {parseResponse} from "../core/http.mts";
import {requireFields} from "../core/provider.mts";
import {complete, recordId, records, relativeName} from "../core/records.mts";

export type RainYun = {provider: "rainyun", zone: string, domainId: string, apiKey: string};

export function rainyun(cfg: RainYun, ctx: Context) {
  requireFields(cfg, ["domainId", "apiKey"]);
  if (!/^[1-9]\d*$/.test(cfg.domainId)) throw Error("Invalid RainYun domain ID");
  const url = "https://api.v2.rainyun.com/product/domain/" + cfg.domainId + "/dns";
  async function call(method: string, params: string, payload?: object) {
    const res = parseResponse(await ctx.send(url + params, method,
      {"x-api-key": cfg.apiKey, "content-type": "application/json"}, JSON.stringify(payload)));
    if (res.code !== 0) throw Error("RainYun request failed");
    return res.data;
  }
  return records({
    async list(name) {
      const data = await call("GET", "?limit=100&page_no=1");
      const rr = relativeName(name, cfg.zone);
      return complete(data.Records ?? [], data.TotalRecords)
        .filter(r => r.type === "TXT" && [rr, name].includes(r.host.toLowerCase().replace(/\.$/, "")))
        .map(r => ({id: recordId(r.record_id), value: r.value}));
    },
    async add(name, value) {
      const data = await call("POST", "", {host: relativeName(name, cfg.zone), value,
        type: "TXT", line: "DEFAULT", ttl: 300, level: 1});
      return recordId(data?.record_id ?? data);
    },
    async remove(id) { await call("DELETE", "?record_id=" + id); },
  });
}
