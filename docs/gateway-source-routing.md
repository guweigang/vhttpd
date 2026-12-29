# Gateway 来源路由与验证

[设计稿](traffic-policy-design.md) 的入口匹配实现使用 V2 TOML。按声明顺序选择第一条满足所有条件的规则。同一列表内任一项命中即可。已有 `match.hosts` 保留端口和尾点语义。新增的 `match.host_suffixes` 按域名标签边界匹配根域及子域，忽略大小写、端口和一个尾点，不接受 IP 字面量。

## 配置示例

下面的片段假定已有 HTTP 监听器 public 和三个业务适配器。只有入口确实经过可信反向代理时才添加 client_address 表。默认直接使用套接字对端。

```toml
[listeners.public.client_address]
mode = "xff"
trusted_proxies = ["10.20.0.0/24", "2001:db8:20::/64"]
max_hops = 8
max_header_bytes = 1024

[network.geoip]
database = "data/geo/country.mmdb"
sha256 = "<替换为本地文件的 64 位 SHA-256 十六进制摘要>"

[adapters.forbidden]
kind = "fixed-response"
options.status = "403"
options.body = "Forbidden"

[[pipelines]]
id = "office"
ingress = "listener:public"
match.host_suffixes = ["example.test"]
match.paths = ["/ops", "/ops/*"]
match.source_cidrs = ["192.0.2.0/24", "2001:db8:1::/48"]
egress = "adapter:ops"

[[pipelines]]
id = "office.deny"
ingress = "listener:public"
match.paths = ["/ops", "/ops/*"]
egress = "adapter:forbidden"

[[pipelines]]
id = "docs.jp"
ingress = "listener:public"
match.paths = ["/help", "/help/*"]
match.source_countries = ["JP"]
egress = "adapter:docs-jp"

[[pipelines]]
id = "public.default"
ingress = "listener:public"
match.paths = ["*"]
egress = "adapter:public"
```

- 网段按二进制匹配。映射 IPv4 先归一。禁止信任 /0。示例地址用于测试，部署前替换为真实网段。上游代理应覆盖客户端提供的转发链，或追加实际对端。
- 只在直连对端受信时处理单个 X-Forwarded-For，从右向左跳过可信代理。缺失、重复、超限、非法或全部可信时来源未知。未知来源跳过来源条件，因此受限路径需要显式拒绝。固定响应的 options.status 要用字符串。
- 内部转发沿用已解析的地址。启用来源解析的入口清理来源身份头，用已确认的来源重建 XFF。
- 使用本地只读 [MaxMind DB v2](https://maxmind.github.io/MaxMind-DB/) Country 库。相对路径以主配置目录为基准。有国家匹配条件或生效的 source_country 缓存分区时加载，校验摘要、元数据、节点和记录指针，按需读取 country.iso_code。私网、保留地址、无记录和读取失败均不命中国家条件。无在线查询。地址地域可能受 VPN 和运营商影响，应用仍需独立授权。
- 变更可信代理配置需要重启监听器。更换地域库时修改文件引用和摘要并重新加载运行计划。暂未提供独立的数据库热切换、出口地域路由或自动下载。
- 管理界面试算中的 IP 填直接对端。模拟代理时在请求头中填写 X-Forwarded-For。试算只返回条件和路由结果。规则编辑器无法无损往返的自定义路由沿用只读保护。

## 响应缓存、流式上传和后台调度

为引擎配置缓存资源，在 Pipeline 的 policies 引用对应的缓存策略，并设置正 TTL。默认按最终命中的路由共享同一资源，来源条件不会自动把缓存拆成每个 IP 一份。不同监听器、Pipeline、出口、协议、Host、方法、原始或改写后的目标分别隔离。授权头、会话 Cookie、Range、事件流、私有响应等仍遵守既有绕过规则。

```toml
[policies.cache.page]
ttl_ms = 60000
vary = [] # 默认，可省略

[policies.cache.localized]
ttl_ms = 60000
vary = ["source_country"]

[policies.cache.address]
ttl_ms = 60000
vary = ["source_ip"]
```

例如在已有 Pipeline 内设置 `policies = ["policy:cache/localized"]`，并配置上面的 `[network.geoip]`。即使没有国家匹配条件，分区也会使用地域库。相同请求的路由匹配与缓存分区复用同一次地域查询。按 IP 分区时 IPv4 和映射 IPv4 共用一份。

这里的 `vary` 只接受上述来源维度，可同时指定两项。未知或重复字段会导致配置校验失败。它不解析任意 HTTP 请求头，也不会设置 HTTP Vary 响应头。显式维度缺值时跳过读写（`vary_unresolved`）。如果上游根据地址定制内容，请显式按地址分区或禁用缓存。[实测与复现步骤](gateway-cache-benchmark.md)。

上传和后台调度预判在请求上下文建立前同步借用连接描述符，通过套接字获取直接对端，沿用监听器信任规则并清理预判用的来源头副本。正式分派时重新检查路由和限制。支持原有直接代理的定长、分块和 Expect 上传。无转换的显式固定拒绝响应可以在读取大请求体之前返回。升级、需要转换请求体的路由和内部转发仍按既有处理路径执行。

## 验证

```sh
export VHTTPD_TEST_MMDB=/tmp/GeoIP2-Country-Test.mmdb
make prod VHTTPD_BIN=/tmp/vhttpd-edge
export VHTTPD_BIN=/tmp/vhttpd-edge
python3 tests/e2e/gateway_source_test.py
python3 tests/e2e/gateway_policy_io_test.py
python3 tests/e2e/http_forward_test.py
python3 tests/e2e/pipeline_explain_test.py
bash bench/gateway_match.sh 2252129b
```

实测使用 [MaxMind 公开测试库](https://github.com/maxmind/MaxMind-DB/blob/main/test-data/GeoIP2-Country-Test.mmdb)，摘要为 `36d2b906033bf2d0337f0600e9ff7bba7120671ec32ac5418c986c39f5490274`。未设置环境变量时仍会执行内置合成库测试，HTTP 测试跳过真实库样例。仓库不分发数据库。Python 仅用于现有 HTTP 测试框架。

## 原有路由性能

macOS arm64，V 0.5.3 c847bed，clang，-prod。脚本提取生产版编译路由扫描函数，用同一请求对比 2252129b 与当前代码。精确 Host 加路径前缀，无新增条件。每个样本预热 50 批，统计 2,001 批，交替执行七轮后对每个指标取中位数。延迟为各批平均每次查找的分位数，吞吐为计时区间内每秒查找数。这里不含 TLS、HTTP 解析、应用执行或网络往返。


| 规则数 | 位置 | P50 ns | P95 ns | P99 ns | P99 变化 | 查找数/秒 | 吞吐变化 |
|---:|---|---:|---:|---:|---:|---:|---:|
| 10 | 首条 | 42 → 23 | 47 → 24 | 94 → 46 | -51.1% | 22941585 → 42266872 | 84.2% |
| 10 | 末条 | 352 → 260 | 427 → 321 | 481 → 336 | -30.1% | 2773453 → 3771799 | 36.0% |
| 10 | 未命中 | 310 → 232 | 375 → 295 | 425 → 314 | -26.1% | 3091180 → 4217971 | 36.5% |
| 16 | 首条 | 42 → 23 | 44 → 24 | 96 → 31 | -67.7% | 23132719 → 41445047 | 79.2% |
| 16 | 末条 | 541 → 440 | 648 → 527 | 694 → 558 | -19.6% | 1816409 → 2255755 | 24.2% |
| 16 | 未命中 | 504 → 427 | 624 → 526 | 651 → 557 | -14.4% | 1917978 → 2268286 | 18.3% |
| 100 | 首条 | 39 → 24 | 43 → 24 | 116 → 39 | -66.4% | 23861585 → 40516320 | 69.8% |
| 100 | 末条 | 3230 → 2659 | 4184 → 3519 | 4362 → 3731 | -14.5% | 301633 → 362718 | 20.3% |
| 100 | 未命中 | 2991 → 2343 | 3874 → 3300 | 4038 → 3617 | -10.4% | 325340 → 408924 | 25.7% |
| 128 | 首条 | 38 → 23 | 45 → 25 | 119 → 27 | -77.3% | 23552778 → 39819206 | 69.1% |
| 128 | 末条 | 4292 → 3365 | 4902 → 4150 | 6147 → 5322 | -13.4% | 226667 → 290489 | 28.2% |
| 128 | 未命中 | 4504 → 3367 | 5649 → 4519 | 6839 → 5752 | -15.9% | 214267 → 282686 | 31.9% |
| 1000 | 首条 | 42 → 23 | 45 → 25 | 48 → 28 | -41.7% | 22361729 → 39763995 | 77.8% |
| 1000 | 末条 | 40776 → 29880 | 43838 → 32677 | 89479 → 81953 | -8.4% | 23750 → 31895 | 34.3% |
| 1000 | 未命中 | 38786 → 26875 | 42151 → 28974 | 89229 → 77093 | -13.6% | 24482 → 35638 | 45.6% |

### 中间轮次与波动

以下是每轮 401 批的探索性测试。表中列出 P99 增幅超过 5% 的全部场景。各轮都有独立的同机基线，不能把不同轮次的绝对值直接相减。

- 与编译重叠，10 条未命中 952 → 1368 ns，16 条末条 1785 → 2543 ns，128 条首条 171 → 272 ns。
- 停止编译后，16 条未命中 1118 → 1383 ns。
- 按需读取一次 Host 后，128 条首条 64 → 122 ns。

把统计样本扩大到 2,001 批后，按需读取 Host 的版本仍有两处超标。100 条首条命中由 116 ns 增至 131 ns，1,000 条首条命中由 53 ns 增至 70 ns。最终版按引用扫描规则，在首次需要时读取一次 Host。请求 Host 与首个候选完全相同且两端均为字母或数字时可直接命中，其他情况沿用原有的空白处理、大小写比较和通配逻辑。

最终版同参数复测见上表。15 组吞吐提升 18.3% 至 84.2%，批均耗时 P99 降低 8.4% 至 77.3%。结果适用于上述普通路由样本。尚未测量线上流量、地域库切换或混合策略的端到端性能。

### 回归范围

macOS 运行了配置、匹配、运行计划、调度、主程序路由、旧编辑器保护测试和三组回环 HTTP 测试。Ubuntu VM 使用同一工作树及 V 0.5.3 c847bed，匹配、配置、计划和调度合计 24 个测试文件通过，整理配置后另跑 18 个测试文件通过，两个集合有重叠。回环测试覆盖真实 TCP 对端、伪造与重复 XFF、直接访问后端、嵌套转发、国家查询、显式 403 和管理试算。最后一次精确 Host 优化单独跑过路由对照和基准。
