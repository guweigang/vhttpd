import type {Context} from "../core/http.mts";
import {sendJSON} from "../core/http.mts";
import {requireFields} from "../core/provider.mts";
import {pages, recordId, records, relativeName} from "../core/records.mts";

export type NameCom = {provider:"namecom", zone:string, username:string, token:string};

export function namecom(cfg: NameCom, ctx: Context) {
  requireFields(cfg, ["username", "token"]);
  const base = "https://api.name.com/core/v1/domains/" + cfg.zone + "/records";
  const headers = {authorization:"Basic " + btoa(cfg.username + ":" + cfg.token)};
  return records({
    async list(name) {
      const rows = await pages(async page => {
        const data = await sendJSON(ctx, base + "?page=" + page + "&perPage=100", "GET", headers);
        return {rows:data.records, next:data.nextPage || null};
      }, 1);
      return rows.filter(r => r.type === "TXT" && r.host.toLowerCase() === relativeName(name, cfg.zone))
        .map(r => ({id:recordId(r.id), value:r.answer}));
    },
    async add(name, value) {
      const data = await sendJSON(ctx, base, "POST", headers,
        {host:relativeName(name, cfg.zone), type:"TXT", answer:value, ttl:300});
      return recordId(data.id);
    },
    async remove(id) { await sendJSON(ctx, base + "/" + id, "DELETE", headers); },
  });
}
