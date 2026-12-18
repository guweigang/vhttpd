# Pipeline 设计与配置

一条 Pipeline 声明一条分发规则。它指定流量从哪里进入、哪些请求能命中、要做哪些处理，最后交给谁。多条 Pipeline 可以共用一个入口，也可以引用同一个出口。

**同进程选 Forward，跨进程或跨服务器选 Proxy。** 判断依据是目标应用是否由当前 vhttpd 进程托管。同一台机器上的另一个进程也要走 Proxy。

## 从一条请求看设计

假设客户端访问 `https://example.com/api/orders`。Gateway 的 HTTPS 监听器完成 TLS 握手，网关管线按 Host 和路径选中 `listener:api`。同一请求随后进入 API 应用，重新匹配该应用的规则，经过校验后由 HTTP Handler 调用 VJSX。如果客户端访问 `/legacy/orders`，网关则可以直接调用 Proxy 引擎访问另一台服务器。

```mermaid
flowchart LR
    Client[客户端] --> Edge[HTTPS Listener]
    Edge --> Match{网关 Pipeline}
    Match -->|/api| Local[Forward 到 listener:api]
    Local --> Rules[API 应用的 Pipeline]
    Rules --> Handler[HTTP Handler] --> VJSX[VJSX 引擎]
    Match -->|/legacy| Adapter[HTTP Handler] --> Proxy[Proxy 引擎]
    Proxy -->|HTTP 或 HTTPS| Remote[外部服务]
    Match -->|其他请求| Reject[固定响应 404]
```

网关中的 `builtin:acme` 负责签发、保存和续期证书。配置 `activation = "when_certificate_ready"` 后，HTTPS 监听器等待可用证书再开始监听。业务请求由原生管线分发，无需经过 ACME 的脚本。

### 对象如何协作

vhttpd 合并主配置和应用组件，将 V2 TOML 编译为 `RuntimePlan`，校验引用和组合约束，再按监听器建立运行时路由。配置通过 `类型:标识` 连接对象，例如 `listener:api` 引用 `[listeners.api]`。

| 对象 | 职责 | 例子 |
| --- | --- | --- |
| Listener | 提供请求入口，可监听网络或仅接收进程内转发 | `listener:gateway` |
| Pipeline | 选择匹配条件、处理规则和出口 | `[[pipelines]]` |
| Transform | 调用原生或 VJSX 处理逻辑 | 路径改写、事件转换 |
| Policy | 声明可复用的限制和行为 | 请求体上限、响应头 |
| Adapter | 定义出口的处理方式 | `http-handler`、`static`、`fixed-response` |
| Engine | 执行具体工作 | `vjsx`、`php-worker`、`proxy` |
| Resource | 提供引擎或适配器使用的资源 | 数据库、缓存、存储 |
| Provider / Relay | 接入外部平台事件或中继流量 | 飞书事件、Relay 请求 |

应用把相关对象打包成可部署的实例。Workbench 使用 `app.json` 管理应用身份和凭据需求，用 `component.toml` 声明监听器、管线等配置。多个应用可以在同一个进程里运行。Forward 引用的是**目标监听器 ID**，应用名和安装目录名可以与它不同。

## Forward 和 Proxy 怎么选

| 项目 | Forward | Proxy |
| --- | --- | --- |
| Pipeline 出口 | `egress = "listener:api"` | `egress = "adapter:backend"` |
| 出口之后 | 进入目标监听器的请求管线 | HTTP Handler 调用 `kind = "proxy"` 的引擎 |
| 寻址 | 当前运行计划内的监听器 ID | 上游 HTTP 或 HTTPS 地址 |
| 请求传递 | 同一连接和请求上下文，无额外 TCP 连接或 HTTP 编解码 | 向上游发起独立的 HTTP 请求 |
| 目标策略 | 目标管线继续执行匹配、校验及业务处理 | 上游服务按收到的请求自行处理 |
| 典型用途 | 同进程的站点、API、管理业务应用 | 同机其他进程、远端服务 |

看到 `adapter:` 时还要继续查看适配器及其引擎。静态文件、固定响应、PHP 和 VJSX 都可以使用适配器出口。只有连接到 Proxy 引擎的 HTTP Handler 才是这里讨论的反向代理。

### Forward 的边界

- 来源和目标都须是 HTTP 协议监听器。入口可启用 TLS，目标须为有请求管线的普通 HTTP 业务监听器。不能把控制平面监听器接入 Forward。
- 网关命中规则后，目标管线会重新匹配原始 Host、方法、路径等。如果网关匹配 `/api`，后端会看到 `/api/orders`。需要去掉前缀时，在目标管线配置改写。
- 转发入口允许 `security` 和 `limits` 策略。Transform、缓存和响应头等处理放在目标管线。循环引用和超过八跳的链路会被拒绝。
- 目标 ID 缺失时配置校验失败。运行中目标不可用时返回 503，不会自动改走 Proxy。
- Forward 不连接后端端口。TCP 目标仍可被直接访问，业务鉴权应放在目标管线。只需进程内转发时可以选择内部监听器。

### 内部监听器

下方完整示例中，若 API 只供网关调用，将整个 `[listeners.api]` 配置块替换为以下内容，保留网关和目标管线。重启后直接访问 18081 的方式随之失效。

```toml
[listeners.api]
protocol = "http"
transport = "internal"
```

内部入口只支持 HTTP，省略 `host`、`port` 和 `tls`。同一实例保留至少一个网络入口。内部入口不能充当控制面、Relay 网络入口或 Proxy 上游。若需要独立探活或其他进程访问 API，保留 TCP 监听器。

仓库中的 `examples/config/internal-listener-v2.toml` 可以直接运行。向网关发送 `GET /api/orders`，带 `X-Client: demo` 返回 200，缺少该头返回 403。

### Workbench 配置

在「应用 → 新建应用 → HTTPS 网关」添加路由，或在已有网关的「编辑路由」里修改。

1. 输入域名和路径前缀，例如 `example.com` 和 `/api`。
2. 选择已有业务应用的 HTTP 监听器，默认生成 Forward。跨进程时选择「外部地址（Proxy）」，填写 `http://127.0.0.1:9000` 或 `https://backend.example.org`。上游地址不要包含业务路径、查询参数、片段或账号密码。
3. 预览并确认部署。编辑已有网关时，「保存路由并预览更新」先保存关联的本地源码，确认更新后才应用到目标环境。

旧模板中的 `kind = "proxy"` 配合 `upstream = "listener:api"` 仍通过本机 TCP 代理。升级运行包后，在 Workbench 重新保存旧网关的路由并确认更新，即可将本地目标迁移为 Forward。手写配置则直接修改管线的 `egress`，确认没有其他引用后再移除闲置的代理适配器和引擎。

## 可运行示例：同一个入口同时使用两种出口

本例用明文 HTTP 和本机地址演示分发，免去证书及 DNS 准备。保存为 `pipeline.toml`。网关监听 18080，同进程的 API 监听 18081，独立的 Python 服务监听 18082。

```toml
version = 2

[listeners.gateway]
protocol = "http"
transport = "tcp"
host = "127.0.0.1"
port = 18080

[listeners.api]
protocol = "http"
transport = "tcp"
host = "127.0.0.1"
port = 18081

# Forward 直接指向目标监听器
[[pipelines]]
id = "gateway.api"
group = "gateway"
ingress = "listener:gateway"
match.hosts = ["example.test", "example.test:18080"]
match.paths = ["/api", "/api/*"]
egress = "listener:api"

# 目标应用仍执行自己的策略
[policies.security.client]
required_headers.x-client = "demo"

[adapters.orders]
kind = "fixed-response"
options.status = "200"
options.body = "local orders"

[[pipelines]]
id = "api.orders"
group = "api"
ingress = "listener:api"
match.methods = ["GET"]
match.paths = ["/api/orders"]
policies = ["policy:security/client"]
egress = "adapter:orders"

# Proxy 通过 HTTP Handler 连接独立进程
[engines.backend]
kind = "proxy"
upstream = "http://127.0.0.1:18082"
preserve_host = true

[adapters.backend]
kind = "http-handler"
engine = "engine:backend"

[[pipelines]]
id = "gateway.legacy"
group = "gateway"
ingress = "listener:gateway"
match.hosts = ["example.test", "example.test:18080"]
match.paths = ["/legacy", "/legacy/*"]
egress = "adapter:backend"

# 每个入口各自兜底
[adapters.missing]
kind = "fixed-response"
options.status = "404"
options.body = "Not Found"

[[pipelines]]
id = "api.missing"
group = "api"
ingress = "listener:api"
match.paths = ["*"]
egress = "adapter:missing"

[[pipelines]]
id = "gateway.missing"
group = "gateway"
ingress = "listener:gateway"
match.paths = ["*"]
egress = "adapter:missing"
```

在第一个终端启动独立的上游服务。

```sh
root=$(mktemp -d)
mkdir "$root/legacy"
printf 'remote orders\n' > "$root/legacy/orders"
python3 -m http.server 18082 --bind 127.0.0.1 --directory "$root"
```

在第二个终端使用支持 Forward 的 vhttpd 启动网关。

```sh
./vhttpd --config pipeline.toml
```

在第三个终端测试。这里用 `X-Client` 演示请求头校验，生产环境应另行配置实际鉴权。

```sh
# 200，local orders。网关和目标应用两条管线均命中
curl -i -H 'Host: example.test' -H 'X-Client: demo' http://127.0.0.1:18080/api/orders

# 403，目标应用拒绝缺少请求头的请求
curl -i -H 'Host: example.test' http://127.0.0.1:18080/api/orders

# 200，remote orders。Python 服务会记录这次请求
curl -i -H 'Host: example.test' http://127.0.0.1:18080/legacy/orders

# 404，/apiary 不属于 /api 路径段
curl -i -H 'Host: example.test' http://127.0.0.1:18080/apiary
```

将 `upstream` 换成另一台服务器的 HTTP 或 HTTPS 地址即可跨主机代理。`preserve_host = true` 保留客户端的 Host。若上游按自己的域名路由，应根据它的要求配置。普通 HTTP 上游需要 WebSocket 升级时，可在代理引擎中设置 `upgrade = ["websocket"]`。当前代理对 Upgrade 要求使用明文 HTTP 上游。

## Pipeline 配置速查

| 字段 | 作用 |
| --- | --- |
| `id` | 管线唯一标识，在合并后的运行计划中不能重复 |
| `group` | 组织关联管线，用于应用归属和展示，不决定匹配优先级 |
| `ingress` | 指定流量来源，常见为 `listener:web`、`provider:feishu`、`relay:edge`，也支持事件入口适配器 |
| `match` | 限定请求或事件的匹配条件 |
| `transforms` | 引用转换逻辑，例如 `["transform:strip-api"]` |
| `policies` | 引用策略，例如 `["policy:limits/api"]` |
| `egress` | 选择目标监听器、适配器或协议支持的终止动作 |

### 匹配顺序与条件

普通 HTTP 路由按同一入口下的配置顺序取首个匹配项。手写 TOML 时把具体规则放前面，`match.paths = ["*"]` 放最后。Workbench 网关模板会先按路径前缀长度降序生成规则。一次命中后，如果策略拒绝请求，处理就此结束，不会尝试下一条路由。

| 条件 | 写法与语义 |
| --- | --- |
| `methods` | `["GET", "HEAD"]`，忽略大小写 |
| `hosts` | 精确匹配 Host，忽略大小写。客户端携带端口时也要列出带端口的值。证书中的 `*.example.com` 不会自动生成子域名路由 |
| `paths` | 精确路径、前缀 `/api/*`、后缀 `*.css` 或全部 `*`。要覆盖前缀本身，写 `["/api", "/api/*"]` |
| `path_regexp`、`path_regexps` | 单个或多个路径正则表达式。路径正则与普通路径任一命中即可 |
| `query` | `match.query = { page = ["1", "2"] }`，按查询参数匹配 |
| `headers` | `match.headers = { x-mode = "preview" }`，按请求头匹配 |
| `metadata` | 由事件或协议入口解释，例如 `match.metadata = { instance = "main" }` |

HTTP 的方法、Host、路径、查询参数和请求头条件需要同时满足。同一列表中的多个候选值只需命中一个。普通 HTTP 路由应显式填写路径或路径正则，仅写 Host 不会匹配所有路径。

### 转换和策略

原生 `http.rewrite` 在构造下游请求目标时生效。以下片段放在目标应用中，再由该应用通往 HTTP Handler 的管线通过 `transforms = ["transform:strip-api"]` 引用。请求 `/api/orders` 将交给处理器执行 `/orders`。

```toml
[transforms.strip-api]
kind = "native"
handler = "http.rewrite"
strip_prefix = "/api"
target = "$path_remainder"
```

VJSX 转换使用 `kind = "vjsx"`，还需要引用 `engine` 并指定 `handler`。转换可以继续传递数据，也可以提前结束处理。策略按其作用阶段执行，例如请求体大小在业务处理前检查，响应头在生成响应时处理。

| 策略类别 | 用途与主要字段 |
| --- | --- |
| `security` | 请求头校验 `required_headers`、查询参数限制 `denied_query_patterns` |
| `limits` | 请求体上限 `max_body_bytes`，另有超时和队列容量字段 |
| `cache` | 缓存时间 `ttl_ms`、`cache_control`、Cookie 绕过规则 |
| `response` | 响应头 `headers` |
| `retry` | 尝试次数和退避参数 |
| `concurrency` | 并发上限、排队、亲和性和 Actor 调度 |

表中列出 V2 配置模型的能力。具体协议、适配器及执行器决定哪些字段会生效。例如，声明 `retry` 并不意味着每个 HTTP 代理请求都会自动重试。

### 其他出口与非 HTTP 场景

- **应用代码**。使用 `http-handler` 适配器连接 VJSX 或 PHP 引擎。换执行器时，入口和匹配条件可以保持不变。
- **静态文件和固定响应**。`static` 可用于资源目录，`fixed-response` 可用于健康检查、404 或跳转。网关的 HTTP 308 跳转由客户端发起新的 HTTPS 请求，和服务端内部 Forward 是两种行为。
- **事件和中继**。Provider 可以按事件元数据匹配并调用 VJSX 转换。Relay 可以将收到的请求交给适配器，或使用该协议支持的 `terminal:ack`、`terminal:reject` 等终止动作。要返回明确的 HTTP 状态码和正文，使用 `fixed-response`。

## 在 Admin UI 模拟请求

从 Workbench 打开运行环境的 Admin UI，进入「Pipeline · 路由 → 模拟请求」。选择正在运行的 HTTP 入口，填写方法、Host、路径和可选请求头。模拟使用已加载的规则，尚未生效的配置草稿不会参与。

用上面的双出口示例，选择 `gateway`，Host 填 `example.test`，依次试三次。

| 输入 | 应看到的结果 |
| --- | --- |
| `GET /api/orders`，不填请求头 | 网关命中 `gateway.api`，Forward 到 `api`，在 `api.orders` 被 `x-client` 校验拒绝，403 |
| 增加一行 `X-Client: demo` | 同一路径到达固定响应出口，配置的状态码为 200 |
| 改为 `GET /legacy/orders` | 第一条规则路径不匹配，下一条命中 Proxy 引擎。不会连接 18082 |

也可向控制面的 `POST /admin/http/explain` 提交 JSON。使用现有 Admin 认证，模拟的业务请求头放在 JSON 内。请用测试数据。请求上限 32 KiB，最多 64 个模拟请求头，Host 单独填写。

```json
{
  "listener": "gateway",
  "method": "GET",
  "target": "/api/orders?page=1",
  "host": "example.test",
  "headers": {"X-Client": "demo"},
  "client_ip": "192.0.2.1",
  "body_bytes": 0
}
```

`steps` 按检查顺序列出每条规则的首个不匹配条件或命中结果。`outcome` 表示模拟终点。模拟只检查普通 HTTP 路由、必需请求头、禁止的查询参数和请求体大小。它不会运行脚本、消费配额、读取缓存或调用业务。协议专用入口、目录重定向和默认处理可能改变真实结果。`no_match` 仅表示没有普通规则命中，无法据此判断实际状态码。

### 对照真实请求

在网关路由点「定位异常」或「查看详情」，展开最近错误样本。慢请求样本和错误样本中的「实际路径」来自完成请求时的采样。Forward 在入口路由下计一次，依次显示经过的监听器和管线。请求头、查询参数和请求体内容不会保存到路径记录中。点「查看 Trace」可检查该路由的错误和耗时至少 1 ms 的保留样本。

新版实例按微秒记录普通 HTTP Forward 的时间轴，父级区间包含下游处理，不能把各跳时长相加。阶段汇总只有累计值，旧版没有起止时间时只显示可用信息。点「定位应用日志」按定位编号筛选最近 200 条请求日志。点「用此入口和方法模拟」只带入入口和方法，其他模拟值需要手动填写。

## 排查路由问题

| 现象 | 先检查 |
| --- | --- |
| 网关返回 404 | Host 是否带端口，路径是否包含前缀本身，兜底规则是否排得太早 |
| Forward 后返回 403 或 404 | 检查目标管线的 Host、方法、完整路径和安全策略。网关命中不保证后端也命中 |
| Proxy 返回 502 | 从网关所在环境检查上游地址、端口、协议和可达性 |
| HTTPS 端口还未监听 | 先确认托管证书是否已就绪，再检查域名路由 |

进一步阅读可参见[多监听器配置](多监听器配置.md)和[执行器配置](执行器配置/执行器配置.md)。仓库中的 `tests/e2e/gateway.toml` 展示 HTTPS 网关生成的完整规则，`examples/config/provider-websocket-feishu.toml` 展示 Provider 事件管线。
