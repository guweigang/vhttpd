import type {Context} from "../core/http.mts";
import {parseResponse} from "../core/http.mts";
import {requireFields} from "../core/provider.mts";
import {page, recordId, records, relativeName} from "../core/records.mts";
import {query} from "../core/signing.mts";

export type NameSilo = {provider:"namesilo", zone:string, apiKey:string};

export function namesilo(cfg: NameSilo, ctx: Context) {
  requireFields(cfg, ["apiKey"]);
  async function call(action: string, args: Record<string,string>) {
    const params = query({version:"1", type:"json", key:cfg.apiKey, domain:cfg.zone, ...args});
    const raw = await ctx.send("https://www.namesilo.com/api/" + action + "?" + params, "GET", {});
    const {reply} = parseResponse(raw);
    if (Number(reply?.code) !== 300) throw Error("NameSilo request failed");
    return reply;
  }
  return records({
    async list(name) {
      const reply = await call("dnsListRecords", {});
      const rr = relativeName(name, cfg.zone);
      return page(reply.resource_record).filter(r => r.type === "TXT" &&
        [rr, name].includes(r.host.toLowerCase().replace(/\.$/, "")))
        .map(r => ({id:recordId(r.record_id), value:r.value}));
    },
    async add(name, value) {
      const data = await call("dnsAddRecord", {rrhost:relativeName(name, cfg.zone), rrtype:"TXT", rrvalue:value, rrttl:"3600"});
      return recordId(data.record_id);
    },
    async remove(id) { await call("dnsDeleteRecord", {rrid:id}); },
  });
}
