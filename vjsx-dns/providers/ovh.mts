import type {Context} from "../core/http.mts";
import {parseResponse} from "../core/http.mts";
import {requireFields} from "../core/provider.mts";
import type {ProviderApi} from "../core/provider.mts";
import {page, recordId, relativeName} from "../core/records.mts";
import {ovhSignature, query} from "../core/signing.mts";

export type OVH = {provider:"ovh", zone:string, applicationKey:string, applicationSecret:string,
  consumerKey:string, region?:"eu" | "ca" | "us"};

export function ovh(cfg: OVH, ctx: Context): ProviderApi {
  requireFields(cfg, ["applicationKey", "applicationSecret", "consumerKey"]);
  const region = cfg.region ?? "eu";
  if (!["eu", "ca", "us"].includes(region)) throw Error("Invalid OVH region");
  const host = region === "us" ? "api.us.ovhcloud.com" : region + ".api.ovh.com";
  const base = "https://" + host + "/1.0/domain/zone/" + cfg.zone;
  async function call(method: string, path: string, payload?: object) {
    const url = base + path;
    const body = payload ? JSON.stringify(payload) : "";
    const time = String(Math.floor(ctx.now().getTime() / 1000));
    const signature = await ovhSignature(cfg.applicationSecret, cfg.consumerKey, method, url, body, time);
    const raw = await ctx.send(url, method, {"content-type":"application/json", "x-ovh-application":cfg.applicationKey,
      "x-ovh-consumer":cfg.consumerKey, "x-ovh-timestamp":time, "x-ovh-signature":signature}, body);
    return raw ? parseResponse(raw) : null;
  }
  async function list(name: string) {
    const params = query({fieldType:"TXT", subDomain:relativeName(name, cfg.zone)});
    return page(await call("GET", "/record?" + params)).map(recordId);
  }
  async function read(id: string, name: string) {
    const row = await call("GET", "/record/" + id);
    if (recordId(row.id) !== id || row.fieldType !== "TXT" || row.subDomain.toLowerCase() !== relativeName(name, cfg.zone))
      throw Error("OVH record changed since creation");
    return row.target;
  }
  const refresh = () => call("POST", "/refresh");
  async function remove(id: string, name: string, value: string) {
    if ((await list(name)).includes(id)) {
      if (await read(id, name) !== value) throw Error("OVH record changed since creation");
      await call("DELETE", "/record/" + id);
    }
    // A previous attempt may have deleted the record but failed to publish the change.
    await refresh();
  }
  return {
    async present(name, value) {
      for (const id of await list(name)) {
        if (await read(id, name) === value) return {created:false};
      }
      const row = await call("POST", "/record", {fieldType:"TXT", subDomain:relativeName(name, cfg.zone), target:value, ttl:300});
      const id = recordId(row.id);
      try { await refresh(); }
      catch (error) { await remove(id, name, value); throw error; }
      return {created:true, id};
    },
    async cleanup(h) { await remove(recordId(h.id), h.name, h.value); },
  };
}
