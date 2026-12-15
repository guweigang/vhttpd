import type {Context} from "../core/http.mts";
import {sendJSON} from "../core/http.mts";
import {requireFields} from "../core/provider.mts";
import {page, recordId, records, relativeName} from "../core/records.mts";

export type Porkbun = {provider:"porkbun", zone:string, apiKey:string, secretApiKey:string};

export function porkbun(cfg: Porkbun, ctx: Context) {
  requireFields(cfg, ["apiKey", "secretApiKey"]);
  async function call(path: string, args: object = {}) {
    const data = await sendJSON(ctx, "https://api.porkbun.com/api/json/v3/dns/" + path, "POST",
      {"x-api-key":cfg.apiKey, "x-secret-api-key":cfg.secretApiKey}, args);
    if (data?.status !== "SUCCESS") throw Error("Porkbun request failed");
    return data;
  }
  return records({
    async list(name) {
      const data = await call("retrieveByNameType/" + cfg.zone + "/TXT/" + relativeName(name, cfg.zone));
      return page(data.records).filter(r => r.type === "TXT" && r.name.toLowerCase().replace(/\.$/, "") === name)
        .map(r => ({id:recordId(r.id), value:r.content}));
    },
    async add(name, value) {
      const data = await call("create/" + cfg.zone, {name:relativeName(name, cfg.zone), type:"TXT", content:value, ttl:"600"});
      return recordId(data.id);
    },
    async remove(id) { await call("delete/" + cfg.zone + "/" + id); },
  });
}
