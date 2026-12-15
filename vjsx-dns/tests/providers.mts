import {verifyP2} from "./p2.mts";
import {createDNS} from "../index.mts";
import type {DNSConfig} from "../index.mts";

const zone = "example.com";
const name = "_acme-challenge." + zone;
const txt = "a".repeat(43);
const other = "b".repeat(43);
const now = () => new Date("2025-01-01T00:00:00Z");
const configs: DNSConfig[] = [
  {provider:"cloudflare", zone, zoneId:"1".repeat(32), token:"secret"},
  {provider:"aliyun", zone, accessKeyId:"key", accessKeySecret:"secret"},
  {provider:"tencentcloud", zone, secretId:"key", secretKey:"secret"},
  {provider:"route53", zone, zoneId:"Z123", accessKeyId:"key", secretAccessKey:"secret"},
  {provider:"acme-dns", zone, endpoint:"https://dns.example.org", username:"key", password:"secret", subdomain:"uuid"},
  {provider:"aliesa", zone, siteId:"123", accessKeyId:"key", accessKeySecret:"secret"},
  {provider:"huaweicloud", zone, zoneId:"123", projectId:"project", accessKeyId:"key", secretAccessKey:"secret"},
  {provider:"volcengine", zone, zoneId:"123", accessKeyId:"key", secretAccessKey:"secret"},
  {provider:"baiducloud", zone, accessKeyId:"key", secretAccessKey:"secret"},
  {provider:"rainyun", zone, domainId:"123", apiKey:"secret"},
  {provider:"westcn", zone, username:"key", apiKey:"secret"},
];

function check(condition: unknown, message: string) {
  if (!condition) throw Error(message);
}
async function rejects(action: () => Promise<unknown>, expected: string) {
  try { await action(); } catch (e) {
    check(String(e).includes(expected) && !String(e).includes("secret"), "wrong error: " + String(e));
    return;
  }
  throw Error("expected " + expected);
}

// Fixed expected HMACs from independent Python hashlib/hmac canonical request fixtures.
const ali = "59ff4818851b189880b7296be89096f9dcf3a21a871baa4da55a29f0cce0806c";
const tc = "a511f5b62213e9f63180b2999fcb56bec2c4778b534e07569eafda07e6d4cce8";
const aws = "0d925596febb95059cc6504cbdcfc578013a95cd17f9cfce468bc7b606aece0a";

export async function verifyProviders() {
  for (const config of configs) {
    const p = config.provider;
    let calls = 0;
    let stored = "";
    let writes = 0;
    let fault = "";
    function reply(url: string, init: RequestInit) {
      calls++;
      check(init.redirect === "manual" && init.signal, "transport policy");
      const h = init.headers as Record<string,string>;
      const raw = String(init.body || "");
      const body = raw.startsWith("{") ? JSON.parse(raw) : {};
      const u = new URL(url);
      const rows = fault === "empty" ? [] : stored ? [other, stored] : [other];
      function create() {
        check(!stored, "duplicate mutation");
        stored = txt;
        writes++;
      }
      function remove(id: unknown) {
        check(String(id) === "2" && stored === txt, "wrong deletion");
        stored = "";
        writes++;
      }
      const rr = "_acme-challenge";
      const params = u.searchParams;
      if (p === "aliesa") {
        check(u.host === "esa.cn-hangzhou.aliyuncs.com" && h["x-acs-version"] === "2024-09-10", "ESA host");
        const action = h["x-acs-action"];
        if (action === "ListRecords") {
          check(init.method === "GET" && h.authorization.endsWith("9bfd2424f698ee627383cd24750a9616be52116d27a5ebdde9b49a30e792b1e9"), "ESA signature");
          return {RequestId:"ok", TotalCount:rows.length, Records:rows.map((Value,i) =>
            ({RecordName:name, Type:"TXT", RecordId:i+1, Data:{Value}}))};
        }
        check(init.method === "POST", "ESA method");
        if (action === "CreateRecord") {
          check(params.get("RecordName") === name && JSON.parse(params.get("Data")!).Value === txt, "ESA data");
          create();
          return {RequestId:"ok", RecordId:2};
        }
        check(action === "DeleteRecord", "ESA delete");
        remove(params.get("RecordId"));
        return {RequestId:"ok"};
      }
      if (p === "huaweicloud") {
        check(u.host === "dns.cn-north-4.myhuaweicloud.com" && h["x-project-id"] === "project", "Huawei host");
        if (init.method === "GET") {
          check(h.authorization.endsWith("82185c911cb1b40d79678385da6f4500ef0164bf233ef18e48df204f62e67e97"), "Huawei signature");
          const values = fault === "shared" ? [other, stored] : [stored];
          const sets = stored ? [{id:"2", name:name+".", type:"TXT", records:values.map(v => JSON.stringify(v))}] : [];
          if (fault === "deleting") {
            fault = "";
            return {metadata:{total_count:1}, recordsets:[{id:"2", name:name+".", type:"TXT",
              status:"PENDING_DELETE", records:[JSON.stringify(txt)]}]};
          }
          return {recordsets:sets, metadata:{total_count:sets.length}};
        }
        if (init.method === "POST") {
          check(body.name === name+"." && body.type === "TXT" && body.records[0] === JSON.stringify(txt), "Huawei TXT");
          create();
        } else {
          check(init.method === "DELETE", "Huawei method");
          remove(u.pathname.split("/").pop());
          fault = "deleting";
        }
        return {id:"2"};
      }
      if (p === "volcengine") {
        check(u.host === "dns.volcengineapi.com" && init.method === "POST", "Volcengine host");
        const ResponseMetadata = {RequestId:"ok"};
        if (params.get("Action") === "ListRecords") {
          check(h.authorization.endsWith("e71f1fefc9477c8982ceb80d376a3dc820ff8f1af5a179c2b842d4afdd480dca"), "Volcengine signature");
          return {ResponseMetadata, Result:{TotalCount:rows.length, Records:rows.map((Value,i) =>
            ({Host:rr, Type:"TXT", RecordID:String(i+1), Value}))}};
        }
        if (params.get("Action") === "CreateRecord") {
          check(body.ZID === 123 && body.Host === rr && body.Value === txt, "Volcengine data");
          create();
          return {ResponseMetadata, Result:{RecordID:"2"}};
        }
        check(params.get("Action") === "DeleteRecord", "Volcengine delete");
        remove(body.RecordID);
        return {ResponseMetadata};
      }
      if (p === "baiducloud") {
        check(u.host === "dns.baidubce.com" && u.pathname.startsWith("/v1/dns/zone/example.com/record"), "BCE host");
        if (init.method === "GET") {
          check(h.authorization.endsWith("68dd0d61c6ba59f9370c3e12e3311c53cd6a6306bccbdac8d887c6774ad74118"), "BCE signature");
          return {isTruncated:fault === "partial", records:rows.map((value,i) => ({rr,type:"TXT",id:String(i+1),value}))};
        }
        if (init.method === "POST") {
          check(body.rr === rr && body.value === txt && body.type === "TXT", "BCE data");
          create();
        } else {
          check(init.method === "DELETE", "BCE method");
          remove(u.pathname.split("/").pop());
        }
        return "";
      }
      if (p === "rainyun") {
        check(u.host === "api.v2.rainyun.com" && u.pathname === "/product/domain/123/dns" && h["x-api-key"] === "secret", "RainYun auth");
        if (init.method === "GET") return {code:0, data:{TotalRecords:rows.length,
          Records:rows.map((value,i) => ({host:rr,type:"TXT",record_id:i+1,value}))}};
        if (init.method === "POST") {
          check(body.host === rr && body.value === txt && body.type === "TXT", "RainYun data");
          create();
        } else {
          check(init.method === "DELETE", "RainYun method");
          remove(params.get("record_id"));
        }
        return {code:0, data:2};
      }
      if (p === "westcn") {
        const form = new URLSearchParams(raw);
        check(u.host === "api.west.cn" && init.method === "POST" && form.get("domain") === zone &&
          form.get("token") === "0efa608b801bffd3a4fdcad315f87474", "WestCN token");
        if (params.get("act") === "getdnsrecord") return {result:200, data:{total:rows.length,
          items:rows.map((value,i) => ({item:rr,type:"TXT",id:i+1,value}))}};
        if (params.get("act") === "adddnsrecord") {
          check(form.get("host") === rr && form.get("value") === txt && form.get("type") === "TXT", "WestCN data");
          create();
        } else {
          check(params.get("act") === "deldnsrecord", "WestCN delete");
          remove(form.get("id"));
        }
        return {result:200, data:{id:2}};
      }
      if (p === "cloudflare") {
        check(url.startsWith("https://api.cloudflare.com/client/v4/zones/" + "1".repeat(32) + "/dns_records") &&
          h.authorization === "Bearer secret", "cloudflare auth");
        if (init.method === "GET") {
          check(u.searchParams.get("name") === name && u.searchParams.get("type") === "TXT", "cloudflare list");
          return {success:true, result_info:{total_count:rows.length}, result:rows.map((v,i) =>
            ({id:String(i+1), name, type:"TXT", content:'"' + v + '"'}))};
        }
        if (init.method === "POST") {
          check(body.name === name && body.content === txt && body.type === "TXT", "cloudflare payload");
          create();
        } else {
          check(init.method === "DELETE", "cloudflare method");
          remove(url.split("/").pop());
        }
        return {success:true,result:{id:"2"}};
      }
      if (p === "aliyun") {
        check(u.host === "alidns.aliyuncs.com" && init.method === "POST", "aliyun host");
        const params = u.searchParams;
        if (h["x-acs-action"] === "DescribeDomainRecords") {
          check(params.get("RRKeyWord") === "_acme-challenge", "aliyun rr");
          return {RequestId:"r",TotalCount:rows.length,DomainRecords:{Record:rows.map((v,i) =>
            ({RR:"_acme-challenge",Type:"TXT",Value:v,RecordId:String(i+1)}))}};
        }
        if (h["x-acs-action"] === "AddDomainRecord") {
          check(h.authorization.endsWith(ali) && params.get("Value") === txt, "ACS3 signature");
          create();
        } else {
          check(h["x-acs-action"] === "DeleteDomainRecord", "aliyun delete");
          remove(params.get("RecordId"));
        }
        return {RequestId:"r",RecordId:"2"};
      }
      if (p === "tencentcloud") {
        check(u.host === "dnspod.tencentcloudapi.com" && body.Domain === zone, "dnspod host");
        if (h["x-tc-action"] === "DescribeRecordList") {
          if (!rows.length) return {Response:{RequestId:"r",Error:{Code:"ResourceNotFound.NoDataOfRecord"}}};
          return {Response:{RequestId:"r",RecordCountInfo:{TotalCount:rows.length},RecordList:rows.map((v,i) =>
            ({Name:"_acme-challenge",Type:"TXT",Value:v,RecordId:i+1}))}};
        }
        if (h["x-tc-action"] === "CreateRecord") {
          check(h.authorization.endsWith(tc) && body.Value === txt, "TC3 signature");
          create();
        } else {
          check(h["x-tc-action"] === "DeleteRecord", "dnspod delete");
          remove(body.RecordId);
        }
        return {Response:{RequestId:"r",RecordId:2}};
      }
      if (p === "route53") {
        check(u.host === "route53.amazonaws.com", "route53 host");
        if (init.method === "GET") {
          check(h.authorization.endsWith(aws), "SigV4 signature");
          if (!rows.length) return "<ListResourceRecordSetsResponse><ResourceRecordSets/></ListResourceRecordSetsResponse>";
          const xml = rows.map(v => "<ResourceRecord><Value>&quot;" + v + "&quot;</Value></ResourceRecord>").join("");
          return "<ListResourceRecordSetsResponse><ResourceRecordSets><ResourceRecordSet><Name>" + name +
            ".</Name><Type>TXT</Type>" + (fault === "policy" ? "<Weight>1</Weight>" : "") +
            "<TTL>300</TTL><ResourceRecords>" + xml +
            "</ResourceRecords></ResourceRecordSet></ResourceRecordSets></ListResourceRecordSetsResponse>";
        }
        const parts = raw.split("<Action>CREATE</Action>");
        if (fault === "empty") {
          check(parts.length === 2 && !raw.includes("<Action>DELETE") && parts[1].includes(txt), "create first TXT");
          create();
          return "<ChangeResourceRecordSetsResponse><ChangeInfo><Status>PENDING</Status></ChangeInfo></ChangeResourceRecordSetsResponse>";
        }
        check(parts.length === 2 && parts[0].includes("<Action>DELETE</Action>") &&
          parts.every(s => s.includes(other) && s.includes("<TTL>300</TTL>")), "atomic preservation");
        check(parts[0].includes(txt) === !!stored && parts[1].includes(txt) === !stored, "route53 delta");
        if (stored) remove(2); else create();
        return "<ChangeResourceRecordSetsResponse><ChangeInfo><Status>PENDING</Status></ChangeInfo></ChangeResourceRecordSetsResponse>";
      }
      check(url === "https://dns.example.org/update" && h["x-api-key"] === "secret" &&
        h["x-api-user"] === "key" && body.txt === txt && body.subdomain === "uuid", "delegation");
      create();
      return {txt};
    }

    const dns = createDNS(config, {now, nonce: () => "nonce", fetch: async (url, init) => {
      if (fault === "auth") return {status:403,text:async() => "secret"};
      if (fault === "network") throw Error("url with secret");
      if (fault === "redirect") return {status:302,text:async() => "secret"};
      const result = reply(url, init);
      return {status:200, text:async () => typeof result === "string" ? result : JSON.stringify(result)};
    }});
    await rejects(() => dns.present(name + ".evil", txt), "owner");
    await rejects(() => dns.present(name, "invalid"), "SHA-256");
    check(calls === 0, "invalid input sent");
    const handle = await dns.present(name.toUpperCase() + ".", txt);
    check(handle.created && writes === 1 && stored === txt, "present");
    await rejects(() => dns.cleanup({...handle,zone:"another.org"}), "mismatch");
    if (p === "acme-dns") {
      await dns.cleanup(handle);
      check(handle.lifecycle === "rolling" && calls === 1, "rolling cleanup");
    } else {
      const duplicate = await dns.present(name, txt);
      check(!duplicate.created, "existing value");
      await dns.cleanup(duplicate);
      if (p === "huaweicloud") {
        fault = "shared";
        await rejects(() => dns.cleanup(handle), "changed");
        fault = "";
        await rejects(() => dns.present(name, other), "dedicated");
      }
      if (p === "baiducloud") {
        fault = "partial";
        await rejects(() => dns.cleanup(handle), "Incomplete");
        fault = "";
        stored = other;
        await dns.cleanup(handle);
        check(writes === 1, "unrelated BCE value");
        stored = txt;
      } else if (p !== "route53") {
        stored = other;
        await rejects(() => dns.cleanup(handle), "changed");
        stored = txt;
      }
      await dns.cleanup(JSON.parse(JSON.stringify(handle)));
      check(fault !== "deleting", "asynchronous deletion unconfirmed");
      await dns.cleanup(handle);
      check(writes === 2 && !stored, "idempotent cleanup");
      if (p === "route53") {
        fault = "policy";
        await rejects(() => dns.present(name, txt), "policy");
      }
    }
    if (p !== "acme-dns") {
      fault = "empty";
      const initial = await dns.present(name, txt);
      check(initial.created && writes === 3, "initial creation");
    }
    fault = "auth";
    await rejects(() => dns.present(name, txt), "HTTP 403");
    fault = "network";
    await rejects(() => dns.present(name, txt), "transport failed");
    fault = "redirect";
    await rejects(() => dns.present(name, txt), "HTTP 302");
    console.log("PASS", p);
  }
  await verifyP2();
}
