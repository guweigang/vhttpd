import type {Context} from "../core/http.mts";
import type {ProviderApi} from "../core/provider.mts";
import {requireFields} from "../core/provider.mts";
import {relativeName} from "../core/records.mts";
import {query} from "../core/signing.mts";

export type Namecheap = {provider:"namecheap", zone:string, apiUser:string, apiKey:string,
  clientIp:string, exclusiveZone:true};

type Host = {Name:string, Type:string, Address:string, TTL:string, MXPref?:string};

// Only accept attributes we can decode and safely round-trip through setHosts.
function attrs(raw: string) {
  const result: Record<string,string> = Object.create(null);
  const entities: Record<string,string> = {amp:"&", lt:"<", gt:">", quot:'"', apos:"'"};
  const rest = raw.replace(/\s+(\w+)="([^"<]*)"/g, (_, key:string, value:string) => {
    if (key in result || /&(?!(amp|lt|gt|quot|apos);)/.test(value))
      throw Error("Unsupported Namecheap XML attribute");
    result[key] = value.replace(/&(\w+);/g, (_, entity) => entities[entity]);
    return "";
  });
  if (rest.trim()) throw Error("Invalid Namecheap XML");
  return result;
}

export function namecheap(cfg: Namecheap, ctx: Context): ProviderApi {
  requireFields(cfg, ["apiUser", "apiKey", "clientIp"]);
  if (cfg.exclusiveZone !== true) throw Error("Namecheap requires exclusiveZone=true");
  const [SLD, ...suffix] = cfg.zone.split(".");
  if (!suffix.length) throw Error("Invalid Namecheap zone");
  async function call(action: string, fields: Record<string,string>) {
    const body = query({ApiUser:cfg.apiUser, UserName:cfg.apiUser, ApiKey:cfg.apiKey, ClientIp:cfg.clientIp,
      Command:"namecheap.domains.dns." + action, SLD, TLD:suffix.join("."), ...fields});
    const xml = await ctx.send("https://api.namecheap.com/xml.response", "POST",
      {"content-type":"application/x-www-form-urlencoded"}, body);
    if (!/<ApiResponse\s[^>]*\bStatus="OK"/.test(xml) || !xml.includes("</ApiResponse>") || /<Error\b/.test(xml))
      throw Error("Namecheap request failed");
    return xml;
  }
  async function read() {
    const xml = await call("getHosts", {});
    const match = xml.match(/<DomainDNSGetHostsResult([^>]*)>([\s\S]*?)<\/DomainDNSGetHostsResult>/);
    if (!match) throw Error("Missing Namecheap zone");
    const meta = attrs(match[1]);
    if (meta.Domain?.toLowerCase() !== cfg.zone || meta.IsUsingOurDNS !== "true" ||
        (meta.EmailType && meta.EmailType !== "MX" && meta.EmailType !== "NONE"))
      throw Error("Unsupported Namecheap zone or mail settings");
    const rows: Host[] = [];
    const rest = match[2].replace(/<host(\s[^<>]*)\/>/g, (_, raw) => {
      const r = attrs(raw);
      const allowed = ["HostId","Name","Type","Address","TTL","MXPref","AssociatedAppTitle","FriendlyName","IsActive","IsDDNSEnabled"];
      if (Object.keys(r).some(k => !allowed.includes(k)) || !r.Name || !r.Address ||
          !["A","AAAA","CNAME","MX","NS","TXT","ALIAS"].includes(r.Type) ||
          !/^\d+$/.test(r.TTL) || Number(r.TTL) < 60 || Number(r.TTL) > 60000 ||
          (r.Type === "MX" && !/^\d+$/.test(r.MXPref)) || r.AssociatedAppTitle || r.FriendlyName ||
          (r.IsActive && r.IsActive !== "true") || (r.IsDDNSEnabled && r.IsDDNSEnabled !== "false"))
        throw Error("Unsupported Namecheap host settings");
      rows.push({Name:r.Name, Type:r.Type, Address:r.Address, TTL:r.TTL, MXPref:r.MXPref});
      return "";
    });
    if (rest.trim() || !rows.length) throw Error("Incomplete Namecheap zone");
    return {rows, email:meta.EmailType, snapshot:match[0]};
  }
  async function change(name: string, value: string, add: boolean) {
    const rr = relativeName(name, cfg.zone);
    const zone = await read();
    const matches = zone.rows.filter(r => r.Type === "TXT" && r.Name.toLowerCase() === rr && r.Address === value);
    if (add && matches.length || !add && !matches.length) return false;
    if (matches.length > 1) throw Error("Ambiguous Namecheap record");
    const next = zone.rows.filter(r => r !== matches[0]);
    if (add) next.push({Name:rr, Type:"TXT", Address:value, TTL:"300"});
    if (!next.length) throw Error("Refusing to clear Namecheap zone");
    const form: Record<string,string> = {};
    if (zone.email === "MX") form.EmailType = "MX";
    next.forEach((row, i) => {
      const n = String(i + 1);
      form["HostName" + n] = row.Name;
      form["RecordType" + n] = row.Type;
      form["Address" + n] = row.Address;
      form["TTL" + n] = row.TTL;
      if (row.MXPref) form["MXPref" + n] = row.MXPref;
    });
    // There is no atomic conditional write. The caller must be the zone's sole writer.
    if ((await read()).snapshot !== zone.snapshot) throw Error("Namecheap zone changed before write");
    const result = await call("setHosts", form);
    if (!/<DomainDNSSetHostsResult\s[^>]*\bIsSuccess="true"/.test(result)) throw Error("Namecheap update failed");
    return true;
  }
  return {
    async present(name, value) { return {created:await change(name, value, true)}; },
    async cleanup(handle) { await change(handle.name, handle.value, false); },
  };
}
