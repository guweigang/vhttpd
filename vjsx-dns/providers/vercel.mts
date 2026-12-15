import type {Context} from "../core/http.mts";
import {sendJSON} from "../core/http.mts";
import {requireFields} from "../core/provider.mts";
import {pages, recordId, records, relativeName} from "../core/records.mts";
import {query} from "../core/signing.mts";

export type Vercel = {provider:"vercel", zone:string, token:string, teamId?:string};

export function vercel(cfg: Vercel, ctx: Context) {
  requireFields(cfg, ["token"]);
  const headers = {authorization:"Bearer " + cfg.token};
  const base = "/domains/" + cfg.zone + "/records";
  function url(version: string, suffix: string, params: Record<string,string>) {
    if (cfg.teamId) params.teamId = cfg.teamId;
    const qs = query(params);
    return "https://api.vercel.com/" + version + base + suffix + (qs ? "?" + qs : "");
  }
  return records({
    async list(name) {
      const rows = await pages(async cursor => {
        const params: Record<string,string> = {limit:"100"};
        if (cursor) params.until = String(cursor);
        const data = await sendJSON(ctx, url("v5", "", params), "GET", headers);
        return {rows:data.records, next:data.pagination?.next};
      }, 0);
      return rows.filter(r => r.type === "TXT" && r.name.toLowerCase() === relativeName(name, cfg.zone))
        .map(r => ({id:recordId(r.id ?? r.uid), value:r.value}));
    },
    async add(name, value) {
      const data = await sendJSON(ctx, url("v2", "", {}), "POST", headers,
        {name:relativeName(name, cfg.zone), type:"TXT", value, ttl:300});
      return recordId(data.uid);
    },
    async remove(id) { await sendJSON(ctx, url("v2", "/" + id, {}), "DELETE", headers); },
  });
}
