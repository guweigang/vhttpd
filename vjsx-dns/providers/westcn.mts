import {createHash} from "node:crypto";
import type {Context} from "../core/http.mts";
import {parseResponse} from "../core/http.mts";
import {requireFields} from "../core/provider.mts";
import {complete, recordId, records, relativeName} from "../core/records.mts";
import {query} from "../core/signing.mts";

export type WestCN = {provider: "westcn", zone: string, username: string, apiKey: string};

export function westcn(cfg: WestCN, ctx: Context) {
  requireFields(cfg, ["username", "apiKey"]);
  async function call(action: string, args: Record<string, string>) {
    const time = String(ctx.now().getTime());
    const token = createHash("md5").update(cfg.username + cfg.apiKey + time).digest("hex");
    const body = query({domain: cfg.zone, username: cfg.username, time, token, ...args});
    const res = parseResponse(await ctx.send("https://api.west.cn/api/v2/domain/?act=" + action,
      "POST", {"content-type": "application/x-www-form-urlencoded"}, body));
    if (res.result !== 200 || Number(res.errcode ?? 0) !== 0) throw Error("WestCN request failed");
    return res.data;
  }
  return records({
    async list(name) {
      const data = await call("getdnsrecord", {limit: "100", pageno: "1"});
      const rr = relativeName(name, cfg.zone);
      return complete(data.items ?? [], Number(data.total))
        .filter(r => r.type === "TXT" && r.item.toLowerCase() === rr)
        .map(r => ({id: recordId(r.id), value: r.value}));
    },
    async add(name, value) {
      const data = await call("adddnsrecord", {host: relativeName(name, cfg.zone), type: "TXT", value, ttl: "300"});
      return recordId(data.id);
    },
    async remove(id) { await call("deldnsrecord", {id}); },
  });
}
