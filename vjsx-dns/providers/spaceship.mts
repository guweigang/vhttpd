import type {Context} from "../core/http.mts";
import {sendJSON} from "../core/http.mts";
import {requireFields} from "../core/provider.mts";
import {byValue, pages, relativeName} from "../core/records.mts";

export type Spaceship = {provider:"spaceship", zone:string, apiKey:string, apiSecret:string};

export function spaceship(cfg: Spaceship, ctx: Context) {
  requireFields(cfg, ["apiKey", "apiSecret"]);
  const url = "https://spaceship.dev/api/v1/dns/records/" + cfg.zone;
  const headers = {"x-api-key":cfg.apiKey, "x-api-secret":cfg.apiSecret};
  return byValue({
    async list(name) {
      const rows = await pages(async skip => {
        const data = await sendJSON(ctx, url + "?take=100&skip=" + skip, "GET", headers);
        const end = skip + data.items.length;
        if (!Number.isSafeInteger(data.total) || end > data.total) throw Error("Invalid DNS record count");
        return {rows:data.items, next:end === data.total ? null : end};
      }, 0);
      return rows.filter(r => r.type === "TXT" && r.name.toLowerCase() === relativeName(name, cfg.zone))
        .map(r => r.value);
    },
    async change(name, value, add) {
      const row = {name:relativeName(name, cfg.zone), type:"TXT", value};
      await sendJSON(ctx, url, add ? "PUT" : "DELETE", headers, add ? {items:[{...row, ttl:300}]} : [row]);
    },
  });
}
