import type {Context} from "../core/http.mts";
import {sendJSON} from "../core/http.mts";
import {requireFields} from "../core/provider.mts";
import {complete, recordId, records, relativeName} from "../core/records.mts";
import {query} from "../core/signing.mts";

export type GoDaddy = {provider:"godaddy", zone:string, token:string};

export function godaddy(cfg: GoDaddy, ctx: Context) {
  requireFields(cfg, ["token"]);
  const base = "https://api.godaddy.com/v3/domains/zones/" + cfg.zone + "/dns-records";
  const headers = {authorization:"Bearer " + cfg.token};
  return records({
    async list(name) {
      const rr = relativeName(name, cfg.zone);
      const params = query({type:"TXT", name:rr, pageSize:"100", totalRequired:"true"});
      const data = await sendJSON(ctx, base + "?" + params, "GET", headers);
      return complete(data.items, data.totalItems)
        .filter(r => r.type === "TXT" && r.name.toLowerCase() === rr)
        .map(r => ({id:recordId(r.recordId), value:r.data}));
    },
    async add(name, value) {
      const data = await sendJSON(ctx, base, "POST", headers,
        {name:relativeName(name, cfg.zone), type:"TXT", data:value, ttl:600});
      return recordId(data.recordId);
    },
    async remove(id) { await sendJSON(ctx, base + "/" + id, "DELETE", headers); },
  });
}
