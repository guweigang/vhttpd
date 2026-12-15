import {createContext} from "./core/http.mts";
import type {Options} from "./core/http.mts";
import {bindProvider, normalizeZone} from "./core/provider.mts";
import type {DNSProvider} from "./core/provider.mts";
import {cloudflare} from "./providers/cloudflare.mts";
import {aliyun} from "./providers/aliyun.mts";
import {tencentcloud} from "./providers/tencentcloud.mts";
import {route53} from "./providers/route53.mts";
import {acmedns} from "./providers/acmedns.mts";
import type {Cloudflare} from "./providers/cloudflare.mts";
import type {Aliyun} from "./providers/aliyun.mts";
import type {TencentCloud} from "./providers/tencentcloud.mts";
import type {Route53} from "./providers/route53.mts";
import type {AcmeDNS} from "./providers/acmedns.mts";
import {aliesa} from "./providers/aliesa.mts";
import type {AliESA} from "./providers/aliesa.mts";
import {huaweicloud} from "./providers/huaweicloud.mts";
import type {HuaweiCloud} from "./providers/huaweicloud.mts";
import {volcengine} from "./providers/volcengine.mts";
import type {Volcengine} from "./providers/volcengine.mts";
import {baiducloud} from "./providers/baiducloud.mts";
import type {BaiduCloud} from "./providers/baiducloud.mts";
import {rainyun} from "./providers/rainyun.mts";
import type {RainYun} from "./providers/rainyun.mts";
import {westcn} from "./providers/westcn.mts";
import type {WestCN} from "./providers/westcn.mts";
import {godaddy} from "./providers/godaddy.mts";
import type {GoDaddy} from "./providers/godaddy.mts";
import {namecheap} from "./providers/namecheap.mts";
import type {Namecheap} from "./providers/namecheap.mts";
import {namecom} from "./providers/namecom.mts";
import type {NameCom} from "./providers/namecom.mts";
import {namesilo} from "./providers/namesilo.mts";
import type {NameSilo} from "./providers/namesilo.mts";
import {porkbun} from "./providers/porkbun.mts";
import type {Porkbun} from "./providers/porkbun.mts";
import {vercel} from "./providers/vercel.mts";
import type {Vercel} from "./providers/vercel.mts";
import {spaceship} from "./providers/spaceship.mts";
import type {Spaceship} from "./providers/spaceship.mts";
import {dynadot} from "./providers/dynadot.mts";
import type {Dynadot} from "./providers/dynadot.mts";
import {ovh} from "./providers/ovh.mts";
import type {OVH} from "./providers/ovh.mts";

export {fromRuntime} from "./core/http.mts";
export type {Context, Options} from "./core/http.mts";
export type {DNSProvider, RecordHandle} from "./core/provider.mts";
export type DNSConfig = Cloudflare | Aliyun | TencentCloud | Route53 | AcmeDNS
  | AliESA | HuaweiCloud | Volcengine | BaiduCloud | RainYun | WestCN
  | GoDaddy | Namecheap | NameCom | NameSilo | Porkbun | Vercel | Spaceship | Dynadot | OVH;

export function createDNS(input: DNSConfig, options: Options): DNSProvider {
  const cfg = {...input, zone: normalizeZone(input.zone)};
  const ctx = createContext(cfg.provider, options);
  switch (cfg.provider) {
    case "cloudflare": return bindProvider(cfg, cloudflare(cfg, ctx));
    case "aliyun": return bindProvider(cfg, aliyun(cfg, ctx));
    case "tencentcloud": return bindProvider(cfg, tencentcloud(cfg, ctx));
    case "route53": return bindProvider(cfg, route53(cfg, ctx));
    case "acme-dns": return bindProvider(cfg, acmedns(cfg, ctx));
    case "aliesa": return bindProvider(cfg, aliesa(cfg, ctx));
    case "huaweicloud": return bindProvider(cfg, huaweicloud(cfg, ctx));
    case "volcengine": return bindProvider(cfg, volcengine(cfg, ctx));
    case "baiducloud": return bindProvider(cfg, baiducloud(cfg, ctx));
    case "rainyun": return bindProvider(cfg, rainyun(cfg, ctx));
    case "westcn": return bindProvider(cfg, westcn(cfg, ctx));
    case "godaddy": return bindProvider(cfg, godaddy(cfg, ctx));
    case "namecheap": return bindProvider(cfg, namecheap(cfg, ctx));
    case "namecom": return bindProvider(cfg, namecom(cfg, ctx));
    case "namesilo": return bindProvider(cfg, namesilo(cfg, ctx));
    case "porkbun": return bindProvider(cfg, porkbun(cfg, ctx));
    case "vercel": return bindProvider(cfg, vercel(cfg, ctx));
    case "spaceship": return bindProvider(cfg, spaceship(cfg, ctx));
    case "dynadot": return bindProvider(cfg, dynadot(cfg, ctx));
    case "ovh": return bindProvider(cfg, ovh(cfg, ctx));
    default: throw Error("Unknown DNS provider");
  }
}
