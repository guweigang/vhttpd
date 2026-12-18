# Pipeline 演进计划

目标是让同一份应用路由在进程内、独立进程和远端部署时都容易配置和排查。继续采用按入口顺序首次命中的规则，策略拒绝后立即结束。保留现有 TCP Listener、Adapter 和 Engine 语义。

## P0 · 内部监听器（第一期）

网关终止 TLS、按域名或路径选择应用。应用保留自己的路由和鉴权。原先 Forward 已省去回环 HTTP 请求，但目标仍占用端口；内部监听器进一步取消这个端口。

```toml
version = 2

[listeners.gateway]
protocol = "http"
transport = "tcp"
host = "127.0.0.1"
port = 18080

[listeners.api]
protocol = "http"
transport = "internal"

[[pipelines]]
id = "gateway.api"
ingress = "listener:gateway"
match.paths = ["/api", "/api/*"]
egress = "listener:api"

[policies.security.client]
required_headers.x-client = "demo"

[adapters.orders]
kind = "fixed-response"
options.status = "200"
options.body = "local orders"

[[pipelines]]
id = "api.orders"
ingress = "listener:api"
match.methods = ["GET"]
match.paths = ["/api/orders"]
policies = ["policy:security/client"]
egress = "adapter:orders"
```

- V2 的 HTTP Listener 可显式选择 `internal`。省略 host、port 和 TLS，保留至少一个网络入口。内部入口不参与端口冲突判断、绑定预检或网络服务启动。不得作为控制面、Relay Hub 网络入口或 Proxy 的上游地址。
- 继续创建应用、加载执行器、注册 Forward 目标、记录请求并参与关闭。每一跳按原始请求重新匹配，沿用现有循环检查和八跳限制。内部监听器仅消除直接网络入口，业务鉴权仍由应用负责。
- 迁移时保留监听器 ID、管线及策略，删除绑定参数，调整 transport，重启实例。跨进程时恢复 TCP，并由网关通过 Proxy 访问。部署前检查直接探活、开发工具及旧代理是否仍依赖原端口。
- 验收时用上例请求 `/api/orders`，带 `X-Client: demo` 返回 200，缺失时返回 403。再验证两个内部监听器串联、无额外套接字、非法配置被拒绝、原 TCP 入口仍能直连。示例请求头只用于验证策略。

## P0 · 路由诊断

见 [Admin UI 与 Trace 设计](ADMIN_UI_TRACE_DESIGN.md)。Admin UI 的 Pipeline 页提供普通 HTTP 与 Forward 模拟，Proxy 仅展示引擎。Trace 页展示保留样本的 Forward 路径、逐跳耗时和静态策略拒绝类别。后续完善执行阶段、跨服务关联及冲突检查。

1. **Explain** 使用编译后的计划和真实匹配逻辑，输入入口、方法、Host、路径及可选请求头，逐条解释匹配和跳转。禁止执行处理器、消耗限流额度或请求上游。对依赖运行时状态的判断标为未知。
2. **Trace** 按请求 ID 串联实际经过的监听器、管线、策略、执行器、耗时和最终状态。Admin UI 区分网关未命中、目标策略拒绝和上游失败。默认脱敏，并限制采样与保留时间。
3. **冲突检查** 对同入口重复规则、兜底遮蔽、能证明无交集的 Forward 路径产生警告，列出两条规则的 ID 和配置位置。考虑 Host、方法、请求头与路径的组合。复杂正则无法判定时不推断冲突，不自动重排。

## P1 · 策略复用和 Proxy 治理（规划）

- Policy Group 在编译期按声明顺序展开，校验引用、循环及 Forward 允许的策略类型。用等价的显式策略列表做回归测试。
- Proxy Engine 管理多个上游、权重、连接池、超时和健康状态。先支持故障摘除与恢复，再引入受总时限约束的重试。默认避免重发有副作用的请求。

## P2 · 流量镜像（规划）

保留唯一主响应，旁路异步投递。配置采样、敏感字段过滤、队列容量及超时。队列饱和时丢弃镜像并计数，测试旁路故障不会拖慢主请求。回放环境需要隔离写入和外部调用。
