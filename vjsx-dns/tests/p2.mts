import {createDNS} from "../index.mts";
import type {DNSConfig} from "../index.mts";

const zone = "example.com", rr = "_acme-challenge", name = rr + "." + zone;
const txt = "a".repeat(43), other = "b".repeat(43);
const configs: DNSConfig[] = [
  {provider:"godaddy", zone, token:"secret"},
  {provider:"namecheap", zone, apiUser:"key", apiKey:"secret", clientIp:"192.0.2.1", exclusiveZone:true},
  {provider:"namecom", zone, username:"key", token:"secret"},
  {provider:"namesilo", zone, apiKey:"secret"},
  {provider:"porkbun", zone, apiKey:"key", secretApiKey:"secret"},
  {provider:"vercel", zone, token:"secret", teamId:"team"},
  {provider:"spaceship", zone, apiKey:"key", apiSecret:"secret"},
  {provider:"dynadot", zone, apiKey:"key", apiSecret:"secret"},
  {provider:"ovh", zone, applicationKey:"key", applicationSecret:"secret", consumerKey:"consumer"},
];

function check(test: unknown, label: string) {
  if (!test) throw Error(label);
}
async function rejects(action: () => unknown, expected: string) {
  try { await action(); }
  catch (e) {
    check(String(e).includes(expected) && !String(e).includes("secret"), "unexpected error " + String(e));
    return;
  }
  throw Error("expected " + expected);
}

export async function verifyP2() {
  for (const cfg of configs) {
    const p = cfg.provider;
    let stored = "", fault = "", writes = 0, reads = 0, refreshes = 0;
    function add(data: string) {
      check(data === txt && !stored, p + " wrong creation");
      stored = txt;
      writes++;
    }
    function remove(id: unknown) {
      check(String(id) === "2" && stored === txt, p + " wrong deletion");
      stored = "";
      writes++;
    }
    function reply(url: string, init: RequestInit) {
      const u = new URL(url), q = u.searchParams, path = u.pathname;
      const method = init.method, h = init.headers as Record<string,string>;
      const raw = String(init.body || ""), body = /^[{\[]/.test(raw) ? JSON.parse(raw) : {};
      const rows = stored ? [other, stored] : fault === "empty" ? [] : [other];
      check(init.redirect === "manual" && init.signal && u.protocol === "https:", p + " transport");
      if (p === "godaddy") {
        check(u.host === "api.godaddy.com" && path.startsWith("/v3/domains/zones/example.com/dns-records") &&
          h.authorization === "Bearer secret", "GoDaddy auth");
        if (method === "GET") {
          check(q.get("name") === rr && q.get("type") === "TXT" && q.get("totalRequired") === "true", "GoDaddy filters");
          return {items:rows.map((data,i) => ({name:rr,type:"TXT",recordId:String(i+1),data})),
            totalItems:rows.length + (fault === "partial" ? 1 : 0)};
        }
        if (method === "POST") {
          check(body.type === "TXT" && body.name === rr && body.ttl >= 600, "GoDaddy payload");
          add(body.data);
          return {recordId:"2"};
        }
      } else if (p === "namecheap") {
        const form = new URLSearchParams(raw);
        check(u.host === "api.namecheap.com" && method === "POST" && form.get("SLD") === "example" &&
          form.get("TLD") === "com" && form.get("ApiKey") === "secret" && form.get("ClientIp") === "192.0.2.1", "Namecheap auth");
        if (form.get("Command") === "namecheap.domains.dns.getHosts") {
          reads++;
          const ttl = fault === "race" && reads % 2 ? "601" : "600";
          const type = fault === "unsafe" ? "CAA" : "TXT";
          return '<ApiResponse Status="OK"><DomainDNSGetHostsResult IsUsingOurDNS="true" Domain="example.com">' +
            '<host Name="@" Type="' + type + '" Address="one&amp;two" TTL="' + ttl + '"/>' +
            rows.map(v => '<host Name="' + rr + '" Type="TXT" Address="' + v + '" TTL="300"/>').join("") +
            '</DomainDNSGetHostsResult></ApiResponse>';
        }
        check(form.get("Command") === "namecheap.domains.dns.setHosts" && form.get("HostName1") === "@" &&
          form.get("Address1") === "one&two" && form.get("TTL1") === "600", "Namecheap unrelated host");
        if (fault !== "empty") check(form.get("Address2") === other, "Namecheap other TXT");
        if (stored) {
          check(!form.has("Address3"), "Namecheap cleanup");
          remove(2);
        } else add(form.get(fault === "empty" ? "Address2" : "Address3")!);
        return '<ApiResponse Status="OK"><DomainDNSSetHostsResult IsSuccess="true"/></ApiResponse>';
      } else if (p === "namecom") {
        check(u.host === "api.name.com" && path.startsWith("/core/v1/domains/example.com/records") &&
          h.authorization === "Basic a2V5OnNlY3JldA==", "Name.com auth");
        if (method === "GET") {
          if (q.get("page") === "1") return {records:[{type:"A"}], nextPage:2};
          return {records:rows.map((answer,i) => ({host:rr,type:"TXT",id:i+1,answer}))};
        }
        if (method === "POST") {
          check(body.host === rr && body.type === "TXT", "Name.com data");
          add(body.answer);
          return {id:2};
        }
      } else if (p === "namesilo") {
        check(method === "GET" && u.host === "www.namesilo.com" && q.get("key") === "secret" &&
          q.get("domain") === zone && q.get("type") === "json", "NameSilo auth");
        if (path === "/api/dnsListRecords") return {reply:{code:300, resource_record:rows.map((value,i) =>
          ({host:name,type:"TXT",record_id:String(i+1),value}))}};
        if (path === "/api/dnsAddRecord") {
          check(q.get("rrhost") === rr && q.get("rrtype") === "TXT", "NameSilo data");
          add(q.get("rrvalue")!);
        } else {
          check(path === "/api/dnsDeleteRecord", "NameSilo delete");
          remove(q.get("rrid"));
        }
        return {reply:{code:300,record_id:"2"}};
      } else if (p === "porkbun") {
        check(u.host === "api.porkbun.com" && method === "POST" && h["x-api-key"] === "key" &&
          h["x-secret-api-key"] === "secret", "Porkbun auth");
        if (path.endsWith("/retrieveByNameType/example.com/TXT/" + rr)) return {status:"SUCCESS",
          records:rows.map((content,i) => ({id:String(i+1),name,type:"TXT",content}))};
        if (path.endsWith("/create/example.com")) {
          check(body.name === rr && body.type === "TXT", "Porkbun data");
          add(body.content);
        } else {
          check(path.endsWith("/delete/example.com/2"), "Porkbun delete");
          remove(2);
        }
        return {status:"SUCCESS",id:"2"};
      } else if (p === "vercel") {
        check(u.host === "api.vercel.com" && q.get("teamId") === "team" && h.authorization === "Bearer secret", "Vercel auth");
        if (method === "GET") {
          check(path === "/v5/domains/example.com/records", "Vercel list");
          if (!q.has("until") || fault === "loop") return {records:[{type:"A"}],pagination:{next:42}};
          return {records:rows.map((value,i) => ({id:String(i+1),name:rr,type:"TXT",value})),pagination:{next:null}};
        }
        check(path.startsWith("/v2/domains/example.com/records"), "Vercel path");
        if (method === "POST") {
          check(body.name === rr && body.type === "TXT", "Vercel data");
          add(body.value);
          return {uid:"2"};
        }
      } else if (p === "spaceship") {
        check(u.host === "spaceship.dev" && path === "/api/v1/dns/records/example.com" &&
          h["x-api-key"] === "key" && h["x-api-secret"] === "secret", "Spaceship auth");
        if (method === "GET") return {total:rows.length,items:rows.map(value => ({name:rr,type:"TXT",value}))};
        const row = method === "PUT" ? body.items[0] : body[0];
        check(!body.force && row.name === rr && row.type === "TXT" && row.value === txt, "Spaceship exact value");
        if (method === "PUT") add(row.value);
        else { check(method === "DELETE", "Spaceship delete"); remove(2); }
        return "";
      } else if (p === "dynadot") {
        check(u.host === "api.dynadot.com" && path === "/restful/v2/domains/example.com/records" &&
          h.authorization === "Bearer key", "Dynadot auth");
        if (method === "GET") {
          check(h["x-signature"] === "bmpyYo9wpBlZBrcjmZOGrHdp1nQcsesmr8fxibvpefA=", "Dynadot HMAC");
          return {code:200,data:{glue_info:{dns_sub_list:rows.map(record_value1 =>
            ({sub_host:rr,record_type:"txt",record_value1}))}}};
        }
        const row = body.dns_sub_list[0];
        check(row.sub_host === rr && row.record_type === "txt" && row.record_value1 === txt, "Dynadot value");
        if (method === "POST" && body.add_dns_to_current_setting) add(row.record_value1);
        else { check(method === "DELETE", "Dynadot delete"); remove(2); }
        return {code:200,data:{sub_record_removed_count:1}};
      } else if (p === "ovh") {
        check(u.host === "eu.api.ovh.com" && h["x-ovh-consumer"] === "consumer" &&
          h["x-ovh-application"] === "key", "OVH auth");
        if (method === "GET" && path.endsWith("/record")) {
          check(h["x-ovh-signature"] === "$1$788741ec6bf1cae674762b6a4dc6dce9221504d9", "OVH signature");
          return rows.map((_,i) => i+1);
        }
        if (method === "GET") {
          const id = Number(path.split("/").pop());
          return {id,fieldType:"TXT",subDomain:rr,target:rows[id-1]};
        }
        if (method === "POST") {
          if (path.endsWith("/refresh")) { refreshes++; return "null"; }
          check(body.fieldType === "TXT" && body.subDomain === rr, "OVH data");
          add(body.target);
          return {id:2};
        }
      }
      check(method === "DELETE", p + " unexpected method");
      remove(path.split("/").pop());
      return "";
    }
    let failure = "";
    const options = {now:() => new Date("2025-01-01T00:00:00Z"), fetch:async (url:string, init:RequestInit) => {
      if (fault === "redirect") return {status:302, text:async () => "secret"};
      if (fault === "network") throw Error(url + "secret");
      try {
        const result = reply(url, init);
        return {status:200,text:async () => typeof result === "string" ? result : JSON.stringify(result)};
      } catch (err) { failure = String(err); throw err; }
    }};
    const dns = createDNS(cfg, options);
    try {
      if (p === "namecheap") {
        await rejects(() => createDNS({...cfg,exclusiveZone:undefined} as unknown as DNSConfig, options), "exclusiveZone");
        fault = "unsafe";
        await rejects(() => dns.present(name, txt), "Unsupported");
        fault = "race";
        await rejects(() => dns.present(name, txt), "changed");
      }
      if (p === "vercel" || p === "godaddy") {
        fault = p === "vercel" ? "loop" : "partial";
        await rejects(() => dns.present(name, txt), "Incomplete");
      }
      fault = "";
      check(!writes, p + " unsafe write");
      const handle = await dns.present(name, txt);
      check(handle.created && stored === txt && writes === 1, p + " create");
      const dup = await dns.present(name, txt);
      check(!dup.created, p + " duplicate");
      await dns.cleanup(dup);
      stored = other;
      if (handle.id) await rejects(() => dns.cleanup(handle), "changed");
      else await dns.cleanup(handle);
      check(writes === 1, p + " changed record was deleted");
      stored = txt;
      await dns.cleanup(JSON.parse(JSON.stringify(handle)));
      await dns.cleanup(handle);
      check(!stored && writes === 2, p + " idempotence");
      if (p === "ovh") check(refreshes >= 2, "OVH refresh");
      fault = "empty";
      check((await dns.present(name, txt)).created && writes === 3, p + " new owner");
      fault = "redirect";
      await rejects(() => dns.present(name, txt), "HTTP 302");
      fault = "network";
      await rejects(() => dns.present(name, txt), "transport failed");
    } catch (err) { throw Error(p + ": " + (failure || String(err))); }
    console.log("PASS", p);
  }
}
