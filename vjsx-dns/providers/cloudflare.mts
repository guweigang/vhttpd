import type {Context} from "../core/http.mts";
import {requireFields} from "../core/provider.mts";
import {parseResponse} from "../core/http.mts";
import {complete, recordId, records} from "../core/records.mts";
import {query} from "../core/signing.mts";

export type Cloudflare = {provider: "cloudflare", zone: string, zoneId: string, token: string};

export function cloudflare(cfg: Cloudflare, ctx: Context) {
  requireFields(cfg, ["zoneId", "token"]);
  if (!/^[a-f0-9]{32}$/i.test(cfg.zoneId)) throw Error("Invalid Cloudflare zone ID");
  const token = cfg.token;
  const url = "https://api.cloudflare.com/client/v4/zones/" + cfg.zoneId + "/dns_records";
  async function call(method: string, path: string, body = "") {
    const headers = {authorization: "Bearer " + token, "content-type": "application/json"};
    const data = parseResponse(await ctx.send(url + path, method, headers, body));
    if (data.success !== true) throw Error("Cloudflare request failed");
    return data;
  }
  return records({
    async list(name) {
      const data = await call("GET", "?" + query({name, type: "TXT", per_page: "100"}));
      return complete(data.result, data.result_info?.total_count)
        .filter(r => r.name.toLowerCase() === name && r.type === "TXT")
        .map(r => ({id: recordId(r.id), value: r.content.replace(/^"([^"]*)"$/, "$1")}));
    },
    async add(name, value) {
      const data = await call("POST", "", JSON.stringify({name, type: "TXT", content: value, ttl: 60}));
      return recordId(data.result.id);
    },
    async remove(id) { await call("DELETE", "/" + id); },
  });
}
