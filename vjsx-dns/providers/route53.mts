import {query, sigv4} from "../core/signing.mts";
import type {Context} from "../core/http.mts";
import {requireFields} from "../core/provider.mts";
import type {RecordHandle} from "../core/provider.mts";

export type Route53 = {
  provider: "route53", zone: string, zoneId: string, accessKeyId: string,
  secretAccessKey: string, sessionToken?: string
};

const host = "route53.amazonaws.com";
const xmlns = "https://route53.amazonaws.com/doc/2013-04-01/";

// Only accept simple TXT sets. Never round-trip unknown routing policies or aliases.
function readSet(xml: string, name: string) {
  const empty = {ttl: "60", values: [] as string[]};
  if (!/<ListResourceRecordSetsResponse[ >]/.test(xml) || !xml.includes("</ListResourceRecordSetsResponse>"))
    throw Error("Invalid Route 53 list response");
  if (/<ResourceRecordSets\s*\/>/.test(xml)) return empty;
  const sets = xml.match(/<ResourceRecordSets>([\s\S]*?)<\/ResourceRecordSets>/);
  if (!sets) throw Error("Missing Route 53 sets");
  const raw = sets[1].trim();
  if (!raw) return empty;
  const first = raw.match(/^<ResourceRecordSet>\s*<Name>([^<]+)<\/Name>\s*<Type>([^<]+)<\/Type>/);
  if (!first) throw Error("Invalid Route 53 record");
  // ListResourceRecordSets starts at the requested key and may return its successor.
  if (first[1].replace(/\\137/g, "_").replace(/\.$/, "").toLowerCase() !== name || first[2] !== "TXT")
    return empty;
  const simple = raw.slice(first[0].length).match(/^\s*<TTL>(\d+)<\/TTL>\s*<ResourceRecords>([\s\S]+)<\/ResourceRecords>\s*<\/ResourceRecordSet>$/);
  if (!simple) throw Error("Unsupported Route 53 routing policy");
  const values: string[] = [];
  const rest = simple[2].replace(/<ResourceRecord>\s*<Value>([^<]+)<\/Value>\s*<\/ResourceRecord>/g,
    (_, value) => { values.push(value); return ""; });
  if (rest.trim() || !values.length) throw Error("Unsupported Route 53 TXT set");
  return {ttl: simple[1], values};
}

export function route53(config: Route53, ctx: Context) {
  requireFields(config, ["zoneId", "accessKeyId", "secretAccessKey"]);
  const {zoneId, accessKeyId, secretAccessKey, sessionToken} = config;
  if (!/^[A-Z0-9]+$/.test(zoneId)) throw Error("Invalid Route 53 zone ID");
  const path = "/2013-04-01/hostedzone/" + zoneId + "/rrset";
  async function call(params: string, body = "") {
    const headers = await sigv4(accessKeyId, secretAccessKey, host, path, params, body, ctx.now(), sessionToken);
    return ctx.send("https://" + host + path + (params ? "?" + params : ""), body ? "POST" : "GET", headers, body);
  }

  async function change(name: string, value: string, add: boolean) {
    const params = query({maxitems: "1", name: name + ".", type: "TXT"});
    const {ttl, values} = readSet(await call(params), name);
    const quoted = '"' + value + '"';
    const matches = (item: string) => item.replace(/&quot;|&#34;|&#x22;/g, '"') === quoted;
    if (values.some(matches) === add) return false;
    const next = add ? [...values, quoted] : values.filter(v => !matches(v));
    function entry(action: string, items: string[]) {
      const records = items.map(v => "<ResourceRecord><Value>" + v + "</Value></ResourceRecord>").join("");
      return "<Change><Action>" + action + "</Action><ResourceRecordSet><Name>" + name + ".</Name>" +
        "<Type>TXT</Type><TTL>" + ttl + "</TTL><ResourceRecords>" + records +
        "</ResourceRecords></ResourceRecordSet></Change>";
    }
    // A transactional DELETE must match the observed set. A concurrent edit fails
    // the batch instead of being silently overwritten by an unconditional UPSERT.
    const changes = (values.length ? entry("DELETE", values) : "") + (next.length ? entry("CREATE", next) : "");
    const reply = await call("", '<ChangeResourceRecordSetsRequest xmlns="' + xmlns + '">' +
      "<ChangeBatch><Changes>" + changes + "</Changes></ChangeBatch></ChangeResourceRecordSetsRequest>");
    if (!reply.includes("<ChangeInfo>")) throw Error("Invalid Route 53 change response");
    return true;
  }

  return {
    present: async (name: string, value: string) => ({created: await change(name, value, true)}),
    cleanup: async (h: RecordHandle) => { await change(h.name, h.value, false); },
  };
}
