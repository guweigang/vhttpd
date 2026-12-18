# builtin:acme 泛域名证书与 DNS-01 设计

2026-12-15 · P0、P1 和 P2 已接入内置引擎，通过本地签发和续期测试。尚未使用公网 CA 和真实厂商账户验证。

## 范围与决策

保留内置 VJSX ACME 客户端和现有 HTTP-01 默认值。增加显式选择的 DNS-01 和可独立测试的 TypeScript Provider。优先使用宿主 HTTP 和 Web Crypto。发行版内置经过审查的模块，无需安装 Node、Shell 或在运行时下载 SDK。第三方模块作为后续扩展，按可信应用代码管理。

DNS-01 以每个 `[[listeners.https.tls.certificates]]` 配置块为签发单位。一个块中的所有 `hosts` 进入同一个订单和 CSR，共用一张多 SAN 证书、一把私钥和一个 PEM 文件。分成两个块并使用不同 PEM 路径时，仍然独立签发和续期。

## DNS 服务商范围

以 [1Panel 6a889e60 的 getDNSProviderConfig](https://github.com/1Panel-dev/1Panel/blob/6a889e606473884bf3e8f9730584147d9a67efb6/agent/utils/ssl/dns_provider.go#L44) 中的 29 个分支为目标清单。仅对齐服务商范围，不要求兼容 1Panel 的凭据格式或跟进其后续新增项。下表沿用上游标识，批次为建议顺序。前三批已在 [vjsx-dns](../vjsx-dns/README.md) 实现 SDK 并接入内置 ACME，20 家均通过模拟请求测试。第四批 9 家待接入。

| 批次 | 数量 | 1Panel 标识 |
| --- | ---: | --- |
| 1 | 5 | CloudFlare、AliYun、TencentCloud、AWSRoute53、AcmeDNS |
| 2 | 6 | AliESA、HuaweiCloud、Volcengine、BaiduCloud、RainYun、WestCN |
| 3 | 9 | Godaddy、NameCheap、NameCom、NameSilo、PorkBun、Vercel、Spaceship、Dynadot、Ovh |
| 4 | 9 | CloudDns、ClouDNS、Dynu、FreeMyIP、Ionos、IonosCloud、Netcup、RegRu、Technitium |

按厂商 API 文档实现轻量 TS 模块，公共层共享 HTTP、编码、签名基础函数和传播检查。首批覆盖令牌、请求签名、记录集更新及委托验证。每家只实现 DNS-01 所需操作，按需查询区域、写入和清理 TXT。通用 DNS 管理、Shell AST 和解释器不在交付范围内。

逐家记录离线契约测试与真实 staging 验证结果。测试包括凭据错误、重复写入、同名多值、超时和清理重试。仅能按名称清空记录的服务商须先验证安全的替代方案。委托服务需说明记录生命周期。未验证的模块不标为生产可用。

### TODO：P3（第四批，暂缓）

当前保持 20 家，不安排第四批接入。恢复时按下列清单逐家核对 TXT 写入和定向清理能力，再更新 SDK 注册表、内置嵌入清单、配置文档和测试。

- [ ] CloudDns（lego `clouddns`）
- [ ] ClouDNS（lego `cloudns`，与 CloudDns 使用不同配置标识）
- [ ] Dynu
- [ ] FreeMyIP
- [ ] Ionos
- [ ] IonosCloud（与 Ionos 分开配置）
- [ ] Netcup
- [ ] RegRu
- [ ] Technitium

## DNS-01 配置

使用 [完整 DNS-01 示例](../examples/config/acme-dns01-v2.toml)。以下为关键字段。原有 [HTTP-01 配置](../examples/config/acme-v2.toml) 保持默认行为。

```toml
[[listeners.https.tls.certificates]]
hosts = ["example.com", "*.example.com"]
cert = "./acme-state/wildcard.pem"
cert_key = "./acme-state/wildcard.pem"

[engines.acme.options]
directory = "https://acme-staging-v02.api.letsencrypt.org/directory"
state_dir = "acme-state"
listener = "https"
challenge = "dns-01"
dns_provider = "cloudflare"
dns_credentials = "cloudflare-prod"
dns_zone = "example.com"
dns_zone_id = "YOUR_ZONE_ID"
```

该示例覆盖 `example.com` 和 `www.example.com`，不覆盖 `a.b.example.com`。根域和泛域名的授权使用同一个 `_acme-challenge.example.com`。引擎先核对全部授权的名称及 wildcard 标志，跳过已有效的授权，再逐个写入 TXT、等待传播、验证并清理。清理失败时不会用下一条记录覆盖待清理句柄。

从单域证书迁移时，旧证书缺少任一指定 SAN 就会触发重新签发。只有整个配置块验证通过后才会一起激活，续期时也会一次更新全部 SNI 名称。若旧 PEM 不覆盖完整配置，冷启动时该组会等待新证书就绪。

不需要 HTTP-01 路由、http_origin 或 80 端口。DNS-01 引擎作为 HTTPS 监听器的后台任务启动，删除旧配置中指向同一 ACME 引擎的 HTTP 挑战路由。每个引擎选择一个 Provider 和一份凭据。替换示例域名后，创建独占状态目录和 PEM 父目录（0700）。[环境凭据库](CREDENTIAL_PROFILES.md)位于主配置目录中的 `.runtime/credentials/`（0700），使用私有普通文件（0600），禁止使用符号链接。Cloudflare 示例文件为 `cloudflare-prod.json`。

```json
{"type":"cloudflare","values":{"token":"YOUR_SCOPED_DNS_TOKEN"}}
```

只授予目标区域所需权限。Namecheap 会重写整个区域，只有确认独占写入并显式配置 `dns_exclusive_zone = "true"` 后才能启用。其他服务商的标识和 JSON 字段见 [SDK 配置表](../vjsx-dns/README.md)。勿把凭据放进 TOML、日志、版本库或站点公开目录。acme-dns 需要预先完成注册和 CNAME 委托。使用 staging 和生产 CA 时分别配置状态目录和证书路径，避免复用不同 CA 的账户或测试证书。

默认通过 Cloudflare DNS-over-HTTPS 查询挑战名称，会向该解析器发送记录名。可通过 dns_resolver_url 指定自己的 HTTPS DNS JSON 端点，需支持 name 和 type=TXT 参数以及 Status、Answer 字段。每两秒检查一次指定 TXT，支持 CNAME 链，超时由 dns_propagation_timeout_seconds 设置（默认 120 秒，范围 1–900 秒）。单个递归解析器可见不能保证所有权威节点均已同步。

默认每 5 秒检查证书，剩余有效期不超过 30 天且不超过证书总有效期的三分之一时续签。失败后保留旧 PEM，按 30 秒至 1 小时退避。每个引擎串行处理域名，勿跨进程共享可写状态目录。新建的普通 TXT 对应的清理句柄保存在 dns-cleanup.json，删除失败会在下次任务或重启时重试。待清理期间暂停新订单，已有有效证书仍可激活。重复值不删除，acme-dns 由服务端轮换。若写入成功但未收到响应或尚未持久化句柄就中断，需要人工核对残留记录。

## 本地验收

使用项目锁定的 VJSX 和 OpenSSL 构建。测试用临时 CA、模拟 DNS 服务和假凭据，不请求公网证书。

```sh
python3 -B tests/e2e/acme_dns01_test.py ./vhttpd
python3 -B tests/e2e/acme_dns01_test.py ./vhttpd --wildcard-only
python3 -B tests/e2e/acme_dns_cleanup_test.py
python3 -B tests/e2e/acme_sni_test.py ./vhttpd
python3 -B tests/e2e/tls_sni_test.py ./vhttpd
```

DNS-01 端到端测试使用 acme-dns，覆盖根域和泛域名合单、授权顺序颠倒、续期复用部分授权、延迟传播、TLS 热更新、单层匹配和重启复用。清理测试使用 Cloudflare 模拟请求，覆盖 CA 拒绝、删除失败和重启后按 ID 清理。

## 职责边界

- [配置编译器](../src/config/v2_plan_compiler.v) 和 TLS 运行时允许最左侧完整的星号标签。精确 SNI 优先，泛域名只覆盖一层，排除根域和多层子域。证书选择、按目标激活和 HTTP Host 路由分别验证，证书覆盖范围不自动授予路由权限。
- [ACME 应用](../src/builtin_vjsx/acme.mts) 保留账户、签名、轮询、续期、安装和回滚。泛域名拒绝 HTTP-01。订单和 CSR 保留星号，按 [RFC 8555 §7.1.4](https://www.rfc-editor.org/rfc/rfc8555#section-7.1.4) 核对授权中的基础域名和 wildcard 标志，拒绝不匹配的授权。验证证书 SAN 与公钥。
- 按 [RFC 8555 §8.4](https://www.rfc-editor.org/rfc/rfc8555#section-8.4) 计算 TXT 值，使用 base64url(SHA-256(keyAuthorization))，不带填充。记录名为去掉星号后的域名前加 _acme-challenge.。已有效的授权跳过写入。
- 显式指定 zone，由 ACME 任务负责传播检查、超时和重试，确认目标值可见后再通知 CA。
- [引擎桥接](../src/executor/runtime_plan_bridge.v) 直接嵌入 `acme.mts`、`vjsx-dns/index.mts`、`core/` 公共模块和 `providers/` 下的 20 家实现，禁用进程，不需要运行时安装依赖。

## Provider 契约

```ts
interface RecordHandle {
  provider: DNSConfig["provider"]
  lifecycle?: "rolling"
  zone: string
  name: string
  value: string
  id?: string
  created: boolean
}
interface DNSProvider {
  present(fqdn: string, value: string): Promise<RecordHandle>
  cleanup(handle: RecordHandle): Promise<void>
}
```

通过工厂注入受限 HTTP、凭据、时钟和日志。网络请求限制目标源并禁用自动重定向。优先按记录 ID 删除，清理前校验归属。若相同值已存在，返回 created=false 并保留。按记录集更新的服务商必须保留同名其他值并处理并发冲突，无法保证时不启用。无论 CA 成败均在 finally 清理。将待清理句柄写入私有状态，重启后幂等重试，清理失败单独告警，避免掩盖签发结果。

## 选型依据与验证路线

检查 [Certd 04970608](https://github.com/certd/certd/tree/049706082700244f8812be1abdc5f2a3750fed5b/packages/ui/certd-server/src/plugins) 的 27 个非示例 Provider。本机 VJSX 1.0.0 直接加载原始 TS 均遇到装饰器。剥离注册和框架注入后，Cloudflare、DNS.LA、GoDaddy 的模拟请求流程可运行。Cloudflare 重复值可能被当作新记录清理，GoDaddy 删除请求只指定名称与类型。阿里云 pop-core 1.8.0 和腾讯云 SDK 4.1.112 在 Node 可初始化，在 VJSX 补装 assert、querystring 后仍缺 tty、buffer。未进行线上签发。参考其契约，暂不打包 Certd 源码，见[上游许可声明](https://github.com/certd/certd/blob/049706082700244f8812be1abdc5f2a3750fed5b/LICENSE.md)。

1. 参考 [PolyDNS](https://github.com/pervoj/polydns/tree/69c419a1329bf5107eede8caa5dd2abc0accdb9a/packages) 的接口分层。该版本只有 Porkbun，默认校验拒绝 TXT 类型和 _acme-challenge 名称。独立实现上述契约。
2. 以 Cloudflare 为首个真实候选，按上表分批推进。先用固定响应和签名向量验证，禁止测试接触生产密钥。
3. 使用本地假 CA、DNS 和 TLS 客户端测试根域与泛域名并存、同名多值、传播超时、授权失败、重启清理、证书续期及热更新。保留 HTTP-01 回归测试。最终在独立测试域和 staging 验证。

## acme.sh 批量转换实验

**结论**　简单脚本能生成可在 VJSX 直接运行的 TypeScript。当前原型覆盖 4/213，不能据此承诺其余脚本的可转换性。建议将生成器用于离线分析、提取请求样例和回归测试。正式 Provider 通过上述契约接入，独立审查清理、认证和重试行为。

样本为 [acme.sh 3.1.9，提交 73d94363](https://github.com/acmesh-official/acme.sh/tree/73d94363614bc09dcf02ad232273f84fc701d559/dnsapi)。214 个 dns_*.sh 中排除教程 dns_myapi.sh。上游附有 [GPLv3 许可文件](https://github.com/acmesh-official/acme.sh/blob/73d94363614bc09dcf02ad232273f84fc701d559/LICENSE.md)。实验不把上游脚本或生成物纳入发行版，分发转换结果之前需单独确认许可和归属要求。

### 测量方法和结果

[转换原型](../scripts/experiments/dnsapi/convert.py) 按行识别受限语法，转换位置参数、变量展开、配置回退、无参辅助函数、部分条件、返回值及简单 GET/POST。生成的 simulate 函数接受注入的请求回调，不含网络实现。配置由测试输入替代，忽略日志和持久化，辅助函数失败时提前返回。遇到不支持的语句拒绝整个文件，记录首处原因。此原型没有完整 Shell 语法树或等价性保证，不可用于任意脚本的自动发布。

以下为去除部分元数据和整行注释之后的正则匹配，特征可重叠，字符串内容可能造成误计。

| 特征 | 命中脚本数 | 建议处理 |
| --- | ---: | --- |
| _get 或 _post | 205 | 统一 HTTP 适配层，显式状态码、响应头和重定向策略 |
| 单竖线管道符 | 205 | 识别有限的已知数据流，其余人工检查 |
| sed、awk、grep、cut、tr、jq | 202 | 结构化响应优先按字段读取，避免逐条模拟命令 |
| for、while、until | 183 | 抽取区域发现、分页和有界重试 |
| _get_root | 122 | 共享最具体托管区域查找，确认各家返回字段 |
| _hmac、_digest、_sign、openssl | 26 | 固定输入与中间签名向量，逐字节比对 |

209 个拒绝样本的首个原因分别为条件 77、顶层语句 55、命令 38、未加引号的赋值 19、引号组合 16、参数展开 4。首个原因只表示转换停止位置，解决它之后仍可能有其他问题。

### 离线对照测试

[验证脚本](../scripts/experiments/dnsapi/verify.py) 只执行经过 SHA-256 固定的四个上游文件内容，使用假凭据替代配置，通过函数拦截 GET、POST，并将 PATH 指向不存在的目录。参考端使用 /bin/sh 和简化的 acme.sh 函数，目标端使用 VJSX 1.0.0 的 node profile。对照成功与失败返回值、请求顺序、方法、URL 和正文。每个模块测添加、删除及各自的失败响应，另测 nochg 与 TTL 自动清理。源码和静态 bundle 两种运行方式均通过同一组 18 个用例。

| 脚本 | 用例 | 仍需解决 |
| --- | ---: | --- |
| dns_doapi | 4 | 删除只带域名，需验证其他 TXT 值是否保留。URL 含令牌必须脱敏 |
| dns_he_ddns | 5 | rm 直接成功，无实际删除请求 |
| dns_technitium | 5 | 删除带值，TTL 非零时跳过。上游 Expirty_Ttl 与 Expiry_Ttl 拼写不同 |
| dns_tele3 | 4 | 通过 JSON 文本传入 add/rm 和值，生产实现应使用安全序列化 |

尚未验证真实 HTTP 状态、响应头、特殊字符转义、DNS 生效、真实凭据、并发或嵌入式 vhttpd 签发。参考端没有运行完整 acme.sh。相同请求也可能继承上游错误，测试通过不代表满足 RecordHandle 的归属约束。

在仓库根目录运行，依赖 Python 3、/bin/sh 和 vjsx。外部源码目录可使用已有的固定版本检出。转换器要求输出目录尚不存在，避免历史生成物混入结果。

```sh
lab=$(mktemp -d)
rev=73d94363614bc09dcf02ad232273f84fc701d559
curl -fsSL "https://codeload.github.com/acmesh-official/acme.sh/tar.gz/$rev" -o "$lab/acme.tgz"
tar -xzf "$lab/acme.tgz" -C "$lab"
src="$lab/acme.sh-$rev/dnsapi"
python3 -B scripts/experiments/dnsapi/convert.py "$src" "$lab/generated"
python3 -B scripts/experiments/dnsapi/verify.py "$src"
```

generated/results.json 包含源文件摘要、命中特征和首个拒绝位置。verify.py 在独立临时目录重新生成代码并测试，若上游文件变化，先审查差异再更新固定摘要。

### 重点厂商与下一步

- [Cloudflare](https://github.com/acmesh-official/acme.sh/blob/73d94363614bc09dcf02ad232273f84fc701d559/dnsapi/dns_cf.sh) 涉及 IDN、凭据分支、区域查找、JSON 筛选与按 ID 删除。优先实现 Token + 显式 Zone ID 的原生 TS 路径，再补自动区域发现。
- [阿里云](https://github.com/acmesh-official/acme.sh/blob/73d94363614bc09dcf02ad232273f84fc701d559/dnsapi/dns_ali.sh) 涉及查询串编码、时间戳、随机数与 HMAC-SHA1。[腾讯云](https://github.com/acmesh-official/acme.sh/blob/73d94363614bc09dcf02ad232273f84fc701d559/dnsapi/dns_tencent.sh) 涉及 TC3 多阶段 HMAC-SHA256 和记录查询重试。共享字节编码、散列和时间接口，各自维护签名规则。
- [acme-dns](https://github.com/acmesh-official/acme.sh/blob/73d94363614bc09dcf02ad232273f84fc701d559/dnsapi/dns_acmedns.sh) 包含交互注册、状态文件及 JSON 文本提取。将注册和 CNAME 设置移出续期任务，仅接收预配置账户。上游 rm 无实际操作，单独定义委托服务的记录生命周期。
- 保留转换原型作为离线研究工具，停止扩大脚本覆盖率。构建与运行均不依赖该工具。
