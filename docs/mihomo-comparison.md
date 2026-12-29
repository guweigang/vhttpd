# vhttpd 与 Mihomo 对照评审

> 本文记录改造前的实现。当前连接复用和地址解析见[多流复测](hy2-multiplex-benchmark.md)。

**结论**　Gateway 第二阶段可以继续。最值得借鉴的是一次请求只准备一次网络事实，以及 HY2 并发连接的管理方式。前者直接影响入口设计，后者可以单独迭代。暂不引入 Go 运行时、远程规则订阅或面向桌面代理的大量协议选项。

对照对象为本地 vhttpd（0d3a7d41 加第一阶段工作区改动，V c847bed）及 [Mihomo v1.19.36](https://github.com/MetaCubeX/mihomo/releases/tag/v1.19.36)。按 [go.mod](https://github.com/MetaCubeX/mihomo/blob/v1.19.36/go.mod) 追到 [sing-quic 1c242664697a](https://github.com/MetaCubeX/sing-quic/blob/1c242664697a/hysteria2/client.go)，并核对 [HY2 协议](https://v2.hysteria.network/docs/developers/Protocol/)。本文比较源码行为，吞吐和延迟见[实测报告](hy2-benchmark.md)。

## 1. 用一次 Google 登录看 HY2

换票和查询用户信息是两次不同的 HTTPS 请求。两者可以复用到日本出口的 QUIC 连接，各自仍要建立到目标的 TCP 隧道并完成目标 TLS。第二个请求依赖第一个请求的结果，单次登录内部通常是串行的。多用户同时登录时才更容易看到并发复用能力的差异。

| 问题 | vhttpd | Mihomo |
|---|---|---|
| 谁发起连接 | 宿主为一次请求创建带随机凭据、固定目标的回环 CONNECT 入口，再由 V relay 驱动 net.quic | outbound 适配器调用 sing-quic，向上层返回连接对象。比较的是内核接口，外部客户端接入 Mihomo 也可能经过本地代理 |
| 如何确认身份 | HTTP/3 POST /auth，检查 233。配置 CA 与 SNI，声明接收速率 0 | 同一认证协议，进一步读取协商速率与 UDP 能力 |
| 首包时序 | 发送 0x401 TCP 请求，等待目标成功后才返回 CONNECT 200，之后由调用方发送 TLS 数据 | 首次 Write 合并 TCP 请求与首段数据，首次 Read 解析目标应答。能减少等待，但拨号对象返回不代表目标已经接受 |
| 两个用户同时登录 | 一条连接同时只有一个所有者。等空闲连接约 25 ms，未取得就新建。可串行使用最多 8 次，空闲约 8 秒回收 | Client.offer 复用活跃连接，每次 DialConn 开新流。无独立握手超时时锁内建连，配置该超时后并发等待者共享在途建连结果 |
| 资源与超时 | 认证截止时间从握手开始累计 5.2 秒，握手自身上限 4.5 秒。目标应答另计 3.4 秒。特定超时最多尝试两次。桥接循环另有 25 秒总期限 | 连接和握手接受上下文，连接建立后的流有独立读写生命周期。不能据此推断上层请求没有超时 |
| 拥塞与用途 | 当前 V QUIC 使用 NewReno，未按认证响应选择拥塞算法。管理入口限 HTTPS 443，支持 TCP | 按速率配置和协商选择 Brutal 或 BBR，支持 UDP 等更多传输场景 |

源码依据：[V 客户端](../src/hy2/client.v)、[V 中继](../src/hy2/relay.v)、[Mihomo 适配器](https://github.com/MetaCubeX/mihomo/blob/v1.19.36/adapter/outbound/hysteria2.go)、[Go 连接管理](https://github.com/MetaCubeX/sing-quic/blob/1c242664697a/hysteria2/client.go#L205-L295)、[Go 读写](https://github.com/MetaCubeX/sing-quic/blob/1c242664697a/hysteria2/client.go#L706-L742)、[帧格式](https://github.com/MetaCubeX/sing-quic/blob/1c242664697a/hysteria2/internal/protocol/proxy.go)。

### 对现网的三个直接影响

1. **探测正常不能证明业务复用了热连接。** 生产探测周期 60 秒，大于 8 秒空闲期限。空闲时两次探测之间连接通常已经回收。探测和业务还共享同一个出口对象，需分别统计探测与业务的建连耗时。
2. **探测超时和实际释放资源是两件事。** 两轮完整建立的名义预算约为 2 × (5.2 + 3.4) = 17.2 秒，尚未计入其他开销。生产探测超时为 12 秒。[探测器](../src/executor/egress_health.v) 会忽略迟到结果，但超时记账不能证明底层拨号已经停止。建议把剩余期限传到拨号、握手、目标打开与桥接，并测试取消后的存活连接数。
3. **并发登录可能放大握手数量。** 目前未看到 Router 级并发连接上限。建议先增加在途握手数、活跃连接数、复用命中、失败阶段和排队时间，再按出口设置有界连接与等待队列。不要让多个线程直接同时调用现有 pump。若实现多流，应由单一所有者驱动 QUIC，按 stream ID 隔离待收数据、超时、取消和背压。现有 Client.pending 是连接级缓冲，不能直接复用到多流场景。

保持保守的交付边界。应用数据已经发出后不能自动重放 OAuth POST。优先验证取消与资源回收，再评估直接拨号接口、多流及首包合并的收益。25 秒桥接期限只作用于此 HY2 中继，与 Gateway 的 60 秒 MCP 等待是两条路径。

## 2. 策略匹配有哪些可以共用

| 维度 | vhttpd 当前实现 | Mihomo 实现 | 建议 |
|---|---|---|---|
| 普通规则 | 按应用顺序扫描，首个命中终止，空策略默认直连 | 也顺序扫描。代理缺失、PASS、UDP 能力不符等可继续，另有重匹配机制 | 保留明确终止，不让指定出口故障后落到 DIRECT |
| 域名 | 入口完整 Host 保留端口与尾点。出口 URL 主机名转小写、去尾点。后缀包含根域且检查点边界 | RuleHost 可优先选择嗅探得到的主机，域名规则再转小写，后缀同样检查点边界 | 共享比较原语，保留各自输入语义，不给 Gateway 增加嗅探 |
| IP 与地域 | 出口 CIDR 当前只对 IPv4 字面量生效。入口尚无来源网段、地域条件 | netip.Prefix 支持双栈，来源和目标分开。目标条件可按需解析，也支持关闭解析。地域支持 geodata 和 MMDB | 入口从可信对端推导来源，按请求复用解析结果。出口域名不隐式解析，避免与远端实际拨号地址脱节 |
| 规模 | 出口每个策略快照缓存 256 个 host:port 决策，满后清空；未命中时持锁扫描 | 普通规则顺序遍历；域名集合和 CIDR 集合分别有专用数据结构 | 先测高基数与锁竞争，保持原序。入口不能仅用域名和端口缓存最终路由 |
| 全部故障 | 主出口 down 且没有可用备用时 REJECT | fallback 组找不到存活成员时返回首个成员 | 保留拒绝。Mihomo 返回首个成员也不等于自动直连 |

源码依据：[vhttpd 入口](../src/dispatch/http_match.v)、[共享原语](../src/netmatch/match.v)、[出口](../src/egress/router.v)、[缓存](../src/egress/cache.v)、[健康状态](../src/egress/health.v)、[Mihomo 规则循环](https://github.com/MetaCubeX/mihomo/blob/v1.19.36/tunnel/tunnel.go#L661-L721)、[主机选择](https://github.com/MetaCubeX/mihomo/blob/v1.19.36/constant/metadata.go)、[域名后缀](https://github.com/MetaCubeX/mihomo/blob/v1.19.36/rules/common/domain_suffix.go)、[IP-CIDR](https://github.com/MetaCubeX/mihomo/blob/v1.19.36/rules/common/ipcidr.go)、[GeoIP](https://github.com/MetaCubeX/mihomo/blob/v1.19.36/rules/common/geoip.go)、[域名集合](https://github.com/MetaCubeX/mihomo/blob/v1.19.36/rules/provider/domain_strategy.go)、[CIDR 集合](https://github.com/MetaCubeX/mihomo/blob/v1.19.36/rules/provider/ipcidr_strategy.go)、[fallback](https://github.com/MetaCubeX/mihomo/blob/v1.19.36/adapter/outboundgroup/fallback.go#L105-L124)。

### 第二阶段前的取舍

- **先定输入契约。** TCP peer、可信来源、HTTP authority、目标主机、目标 IP 分开存放。IP 只解析一次，保留未知原因。Mihomo 的 SrcIP 已经是地址值，不能直接替代 HTTP 转发链的信任判断。
- **先做双栈测试，再开放来源白名单。** 核对 IPv4、IPv6、IPv4 映射地址、非法前缀、未知来源和伪造转发头。入口增加新能力时保持既有 IPv4 出口行为，避免旧规则意外扩大。
- **先解决解释一致性。** 当前快速入口先看 query 后看 header，运行时先看 header 后看 query。两者都不匹配时可能解释出不同的失败字段。新增来源条件前应规定解释顺序并加交叉测试，不能只检查最终真假。
- **保留简单的有序策略。** Google 两条域名规则用不上大型规则集。在有实际数据前不引入远程订阅、通用规则语言或全局索引。

## 3. 如何验证性能判断

本次本机回归覆盖 HY2 帧、回环代理、域名与网段、出口选择、缓存及健康状态。此前的 [V 基准](../bench/network_match.sh) 比较的是 vhttpd 抽取前后，不能推导对 Go 的性能优势。

公平对比应拆成两个试验。路由试验只比较相同输入与语义的规则，关闭隐式解析，区分解析、缓存命中、缓存未命中，逐条记录命中编号和动作。传输试验使用同一隔离服务端、证书、模拟换票端点和负载，分别测冷启动、两次串行请求、1/8/32 并发、半途取消。统计完整响应时间、握手数、首字节、P95/P99、CPU、内存和失败率。两端测到首字节或完整响应，避免把 Go 提前返回连接对象误判成完成目标建连。不得使用真实 OAuth 授权码作压测。

已完成的 [日本 HY2 实测与策略微基准](hy2-benchmark.md) 列出了测量范围、原始样本及未覆盖的情形。
