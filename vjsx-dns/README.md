# vjsx-dns

独立的 DNS-01 TypeScript 模块，无第三方运行时依赖。当前实现 20 个 Provider 的 TXT 写入与清理接口。已接入 builtin:acme 的签发调度，参见 [DNS-01 配置](../examples/config/acme-dns01-v2.toml) 和 [操作说明](../design-docs/ACME_DNS01_PLAN.md)。

## 目录结构

- [index.mts](index.mts) 导出公共接口，按 `provider` 选择实现。
- [core/](core/) 负责接口和参数校验、TXT 记录管理、HTTP 请求和签名工具。
- [providers/](providers/) 每家一个文件，包含配置类型和 API 实现。具体文件见下方配置表。

新增 Provider 时，在 `index.mts` 更新 `DNSConfig` 和 `createDNS`，将文件加入 [write_builtin_dns_modules](../src/executor/runtime_plan_bridge.v) 的嵌入清单，更新[账户模板](../src/app_meta/credential_templates.json)和[DNS 服务商参数表](../src/app_meta/dns_providers.json)，并在 [tests/providers.mts](tests/providers.mts) 或 [tests/p2.mts](tests/p2.mts) 补充测试。

## 调用

在启用网络能力的 VJSX 应用中使用 `fromRuntime(ctx.runtime)`。该适配器使用 vhttpd 的手动重定向模式和 12 秒超时。独立 Node 环境可以传入 `{fetch}`。自定义网络实现必须支持禁用重定向，不得把密钥、签名、请求 URL 和正文写入日志。

```ts
import {createDNS, fromRuntime} from "./vjsx-dns/index.mts";

const credentials = ctx.runtime.credentials("dns"); // app.json 声明 dns 的类型为 cloudflare
if (!credentials) throw new Error("DNS 凭据不可用");
const dns = createDNS({
  provider: "cloudflare",
  zone: "example.com",
  zoneId: "YOUR_ZONE_ID",
  token: credentials.token,
}, fromRuntime(ctx.runtime));

const handle = await dns.present("_acme-challenge.example.com", challengeValue);
try {
  await waitForPropagation(handle.name, handle.value);
  await validateAuthorization();
} finally {
  await dns.cleanup(handle);
}
```

示例中的凭据、传播检查和 CA 验证由调用方提供。challengeValue 是对 keyAuthorization 做 SHA-256 后得到的 43 字符无填充 base64url 文本。输入完整记录名，去除证书标识符的星号标签。使用 ASCII 域名，国际化域名须先转为 Punycode。可省略末尾的点。

## 配置

每个实例显式指定 `provider` 和 `zone`。凭据由调用方从私有文件或密钥服务注入。

| provider | 额外字段 | 接入方式 |
| --- | --- | --- |
| [cloudflare](providers/cloudflare.mts) | zoneId, token | [DNS Records](https://developers.cloudflare.com/api/dns/records/methods/list/)，按 ID 清理 |
| [aliyun](providers/aliyun.mts) | accessKeyId, accessKeySecret | [云解析 DNS](https://help.aliyun.com/en/dns/api-alidns-2015-01-09-describedomainrecords)，ACS3-HMAC-SHA256 |
| [tencentcloud](providers/tencentcloud.mts) | secretId, secretKey | [DNSPod](https://cloud.tencent.com/document/product/1427/56166)，TC3-HMAC-SHA256，默认线路 |
| [route53](providers/route53.mts) | zoneId, accessKeyId, secretAccessKey，可选 sessionToken | [Route 53](https://docs.aws.amazon.com/Route53/latest/APIReference/API_ChangeResourceRecordSets.html)，全球端点 SigV4，zoneId 仅填 ID |
| [acme-dns](providers/acmedns.mts) | endpoint, username, password, subdomain | [acme-dns](https://github.com/joohoi/acme-dns)，预注册账户和 CNAME，endpoint 为 HTTPS 服务根地址 |
| [aliesa](providers/aliesa.mts) | siteId, accessKeyId, accessKeySecret，可选 region | [阿里云 ESA](https://help.aliyun.com/en/edge-security-acceleration/esa/api-esa-2024-09-10-listrecords)，默认 cn-hangzhou，可选 ap-southeast-1 |
| [huaweicloud](providers/huaweicloud.mts) | zoneId, projectId, accessKeyId, secretAccessKey | [华为云公网 DNS](https://support.huaweicloud.com/api-dns/DeleteRecordSet.html)，使用 cn-north-4 的项目 ID |
| [volcengine](providers/volcengine.mts) | zoneId, accessKeyId, secretAccessKey | [火山引擎云解析](https://api.volcengine.com/api-docs/view?action=ListRecords&serviceCode=dns&version=2018-08-01)，zoneId 填 ZID |
| [baiducloud](providers/baiducloud.mts) | accessKeyId, secretAccessKey | [百度智能云解析 DNS](https://intl.cloud.baidu.com/zh/doc/DNS/s/El4s7lssr-intl)，使用 dns.baidubce.com |
| [rainyun](providers/rainyun.mts) | domainId, apiKey | [雨云域名解析](https://www.rainyun.com/docs/cli/scenarios)，默认线路 |
| [westcn](providers/westcn.mts) | username, apiKey | [西部数码域名业务 API v2](https://www.west.cn/CustomerCenter/doc/domain_v2.html)，账户级 API 密钥，使用 VJSX Node 模式内置的 node:crypto |
| [godaddy](providers/godaddy.mts) | token | [GoDaddy v3](https://developer.godaddy.com/en/docs/api-users/domains/manage/dns)，Bearer PAT，需 domains.domain:read 和 domains.dns:update |
| [namecheap](providers/namecheap.mts) | apiUser, apiKey, clientIp, exclusiveZone | [Namecheap setHosts](https://www.namecheap.com/support/api/methods/domains-dns/set-hosts/)，clientIp 填已加入白名单的出口 IPv4，详见下方限制 |
| [namecom](providers/namecom.mts) | username, token | [Name.com CORE v1](https://www.name.dev/learn/dns-a-record-api-crud-python)，HTTP Basic |
| [namesilo](providers/namesilo.mts) | apiKey | [NameSilo](https://www.namesilo.com/api-reference/pages?uid=dns%2Fdns-add-record)，JSON，按 rrid 删除 |
| [porkbun](providers/porkbun.mts) | apiKey, secretApiKey | [Porkbun v3](https://porkbun.com/api/json/v3/documentation)，需启用域名 API 访问 |
| [vercel](providers/vercel.mts) | token，可选 teamId | [Vercel DNS](https://vercel.com/docs/rest-api/reference/endpoints/dns/list-existing-dns-records)，团队域名在所有请求中传递 teamId |
| [spaceship](providers/spaceship.mts) | apiKey, apiSecret | [Spaceship](https://docs.spaceship.dev/)，需 dnsrecords:read 和 dnsrecords:write |
| [dynadot](providers/dynadot.mts) | apiKey, apiSecret | [Dynadot REST v2](https://www.dynadot.com/domain/api-document)，需已启用 Dynadot DNS |
| [ovh](providers/ovh.mts) | applicationKey, applicationSecret, consumerKey，可选 region | [OVHcloud](https://eu.api.ovh.com/console/?section=%2Fdomain)，region 默认 eu，可选 ca、us，需记录查询、创建、删除和区域 refresh 权限 |

所有 ID 均以字符串填写。表中列出 SDK 参数。使用 `builtin:acme` 时，按[环境凭据库](../design-docs/CREDENTIAL_PROFILES.md)拆分账户凭据和区域配置。例如在主配置目录的 `.runtime/credentials/volc-prod.json` 中保存火山引擎账户。

```json
{"type":"volcengine","values":{"accessKeyId":"YOUR_AK","secretAccessKey":"YOUR_SK"}}
```

在 `[engines.acme.options]` 中引用该账户。

```toml
challenge = "dns-01"
dns_provider = "volcengine"
dns_credentials = "volc-prod"
dns_zone = "example.com"
dns_zone_id = "123456"
```

- 按 ID 操作的 Provider 会先查询同名 TXT，遇到相同值返回 `created: false`。清理时重新核对记录 ID 和值。显式区域须与账户实际托管区域匹配。单页查询不完整时拒绝操作。雨云和西部数码按整个域名查询，当前最多处理 100 条记录。
- 华为云需要独占挑战名称的默认线路 TXT 记录集。存在其他值时停止写入，清理时若记录集已变化则保留并报错。删除后轮询确认，超时交给 ACME 清理重试。请避免其他客户端并发修改同一个记录集。
- 百度云创建接口可能不返回 ID。此时清理按记录名、TXT 类型和挑战值回查，只有唯一匹配时才按 ID 删除。
- GoDaddy 使用 v3 个人访问令牌，按记录 ID 删除。同名 TXT 超过 100 条时拒绝操作。Name.com、Vercel、Spaceship 最多读取 100 页，检测到重复游标会中止。
- Namecheap 的 setHosts 会替换整个区域。仅在 vhttpd 是唯一区域写入方时，才在 ACME 的 TOML 选项中设置 `dns_exclusive_zone = "true"`（直接调用 SDK 时传布尔值 `exclusiveZone: true`）。写入前二次读取比对，无法防止最后一次读取与提交之间的并发修改。仅支持已有普通 A、AAAA、CNAME、MX、NS、TXT、ALIAS 记录的区域。遇到不能保留的属性、动态 DNS、托管邮件等配置会拒绝操作。
- NameSilo 要求在查询参数中携带密钥。请关闭或脱敏出站代理的 URL 日志。Spaceship 和 Dynadot 的 DELETE 请求包含 TXT 值，代理必须保留请求体。OVH 使用本机时间签名，请保持系统时钟同步。
- Route 53 支持简单 TXT 记录集。保留原 TTL 和其他值，用一次事务提交原记录集的 DELETE 和新记录集的 CREATE。并发变更若导致事务失败，应重新读取后重试。暂不支持带路由策略的记录集。
- acme-dns 的 zone 填被验证的基础域名。每个实例只接受对应的 `_acme-challenge.<zone>`。服务端滚动保留最近两个值，句柄带 `lifecycle: "rolling"`，cleanup 不发请求。
- 调用方须按记录名协调并发，持久化返回的句柄并使用同一配置清理。超时后若无法确认写入结果，应先核对记录归属。不要按名称批量删除。尚未提供调度、持久化、区域自动发现和传播检查。

## 测试

在仓库根目录运行。测试仅使用假凭据和模拟响应，宿主测试启动本地回环 HTTP 服务。使用项目锁定的 VJSX 构建 vhttpd。

```sh
vjsx run -r node vjsx-dns/tests/basic.mts
out=$(mktemp -d)
vjsx compile --bundle -r node vjsx-dns/tests/basic.mts -o "$out/dns.vjsx"
vjsx run -r node "$out/dns.vjsx"
VHTTPD_BIN="$PWD/vhttpd" python3 -B vjsx-dns/tests/host.py
```

测试覆盖 20 家请求、固定签名与令牌样例、重复值、同名多值、空列表、清理重试、权限错误及重定向。宿主测试另验证 acme-dns 请求通过 runtime.httpFetch 到达回环服务，确认 302 不会被跟随，并验证 DELETE 携带完整 TXT 请求体。正式上线前仍需独立测试域上的真实 API、权威 DNS 传播和 staging 签发验收。
