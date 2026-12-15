import type {Context} from "../core/http.mts";
import {requireFields} from "../core/provider.mts";
import {parseResponse} from "../core/http.mts";

export type AcmeDNS = {provider: "acme-dns", zone: string, endpoint: string,
  username: string, password: string, subdomain: string};

export function acmedns(cfg: AcmeDNS, ctx: Context) {
  requireFields(cfg, ["endpoint", "username", "password", "subdomain"]);
  const url = new URL(cfg.endpoint);
  if (url.protocol !== "https:" || url.username || url.password || url.search || url.hash)
    throw Error("Expected an HTTPS acme-dns server URL");
  return {
    async present(name: string, value: string) {
      // A registration belongs to one delegated owner, never all children of a zone.
      if (name !== "_acme-challenge." + cfg.zone) throw Error("Unconfigured acme-dns owner");
      const headers = {"x-api-user": cfg.username, "x-api-key": cfg.password, "content-type": "application/json"};
      const body = JSON.stringify({subdomain: cfg.subdomain, txt: value});
      const data = await ctx.send(url.href.replace(/\/$/, "") + "/update", "POST", headers, body);
      if (parseResponse(data).txt !== value) throw Error("acme-dns update mismatch");
      return {created: true, lifecycle: "rolling" as const};
    },
    // acme-dns rotates the last two TXT values. There is no record deletion API.
    async cleanup() {},
  };
}
