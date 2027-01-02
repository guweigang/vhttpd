# VJSX 嵌入式执行器

<cite>
**本文引用的文件**
- [inproc_vjsx_types.v](file://src/executor/inproc_vjsx_types.v)
- [inproc_vjsx_lifecycle.v](file://src/executor/inproc_vjsx_lifecycle.v)
- [inproc_vjsx_lane_pool.v](file://src/executor/inproc_vjsx_lane_pool.v)
- [inproc_vjsx_runtime_session.v](file://src/executor/inproc_vjsx_runtime_session.v)
- [inproc_vjsx_host_api.v](file://src/executor/inproc_vjsx_host_api.v)
- [inproc_vjsx_host_runtime_api.v](file://src/executor/inproc_vjsx_host_runtime_api.v)
- [inproc_vjsx_host_fs_api.v](file://src/executor/inproc_vjsx_host_fs_api.v)
- [inproc_vjsx_host_session_store_api.v](file://src/executor/inproc_vjsx_host_session_store_api.v)
- [inproc_vjsx_websocket_response_codec.v](file://src/executor/inproc_vjsx_websocket_response_codec.v)
- [VJSX_FACADE_REFERENCE.md](file://docs/VJSX_FACADE_REFERENCE.md)
- [EXECUTOR_MODES.md](file://docs/EXECUTOR_MODES.md)
- [INPROC_VJSX_RUNBOOK.md](file://docs/INPROC_VJSX_RUNBOOK.md)
- [08-vjsx-intro.md](file://articles/08-vjsx-intro.md)
- [server_logic_test.v](file://src/server_logic_test.v)
</cite>

## 目录
1. [简介](#简介)
2. [项目结构](#项目结构)
3. [核心组件](#核心组件)
4. [架构总览](#架构总览)
5. [详细组件分析](#详细组件分析)
6. [依赖关系分析](#依赖关系分析)
7. [性能与资源管理](#性能与资源管理)
8. [安全与权限控制](#安全与权限控制)
9. [开发指南与最佳实践](#开发指南与最佳实践)
10. [故障排查](#故障排查)
11. [结论](#结论)

## 简介
本文件系统性阐述 vhttpd 内置的 VJSX 嵌入式执行器，覆盖其架构设计、执行环境、模块加载、线程模型、内存与资源管理、与宿主进程的通信机制、会话与状态持久化、以及面向应用的 Facade API。同时提供开发规范、调试技巧、性能优化建议与安全策略，并给出可运行的示例与最佳实践路径。

## 项目结构
VJSX 执行器位于 executor 模块内，围绕“Lane（执行通道）+ Host（宿主封装）+ Worker（任务派发）”组织：
- 类型与状态：定义执行器全局状态、Lane、Host、配置等核心数据结构
- 生命周期：构造执行器、初始化 Lane/Host、签名探测与热更新准备
- 运行时会话：基于 QuickJS 的 RuntimeSession 工厂，支持 script/node 两种运行画像
- 宿主 API：向 JS 侧暴露 emit/snapshot/sessionStore/config/httpFetch/bridgeDispatch/websocketDispatch 等能力
- 调度与池化：按 RR 选择可用 Lane，支持超时等待与显式 laneId 绑定
- WebSocket 编解码：将 JS 返回规范化为内部命令帧或上游响应

```mermaid
graph TB
subgraph "执行器进程"
A["InProcVjsxExecutor<br/>全局状态与调度"] --> B["VjsxExecutionLane[]<br/>执行通道"]
A --> C["VjsxLaneHost[]<br/>宿主封装(QuickJS Session)"]
A --> D["LaneWorker[]<br/>任务队列与事件循环"]
A --> E["MemoryStateStore[string]<br/>会话存储"]
A --> F["WebSocket 亲和/Actor 映射"]
end
subgraph "JS 应用"
G["入口: default/handle/__vhttpd_handle"] --> H["ctx.runtime / ctx.*"]
H --> I["globalThis.vhttpdHost.*"]
end
A --> |选择/唤醒| B
B --> |调用| C
C --> |eval/call| G
C --> |安装| I
D --> |pump/poll| C
E --> |get/set/patch| I
```

图表来源
- [inproc_vjsx_types.v:1-90](file://src/executor/inproc_vjsx_types.v#L1-L90)
- [inproc_vjsx_lifecycle.v:16-59](file://src/executor/inproc_vjsx_lifecycle.v#L16-L59)
- [inproc_vjsx_runtime_session.v:11-36](file://src/executor/inproc_vjsx_runtime_session.v#L11-L36)
- [inproc_vjsx_host_api.v:18-58](file://src/executor/inproc_vjsx_host_api.v#L18-L58)
- [inproc_vjsx_lane_pool.v:5-30](file://src/executor/inproc_vjsx_lane_pool.v#L5-L30)

章节来源
- [inproc_vjsx_types.v:1-90](file://src/executor/inproc_vjsx_types.v#L1-L90)
- [inproc_vjsx_lifecycle.v:16-59](file://src/executor/inproc_vjsx_lifecycle.v#L16-L59)
- [inproc_vjsx_runtime_session.v:11-36](file://src/executor/inproc_vjsx_runtime_session.v#L11-L36)
- [inproc_vjsx_host_api.v:18-58](file://src/executor/inproc_vjsx_host_api.v#L18-L58)
- [inproc_vjsx_lane_pool.v:5-30](file://src/executor/inproc_vjsx_lane_pool.v#L5-L30)

## 核心组件
- InProcVjsxExecutor 与 VjsxExecutorState：维护全局锁、Lane 列表、Host 列表、WebSocket 亲和/Actor 映射、签名探测与启动钩子状态等
- VjsxExecutionLane：单条执行通道，记录请求计数、健康度、脏标记、并发数、错误信息
- VjsxLaneHost：封装一个 QuickJS RuntimeSession 与可选 ScriptModule，负责入口解析、方法调用、上下文注入与资源释放
- MemoryStateStore[string]：进程内键值存储，用于跨请求/跨通道的轻量会话数据
- RuntimeSessionFactory：根据 runtime_profile 创建 script 或 node 模式的 RuntimeSession，并注入资产根与进程参数
- Host API：通过 HostApiConfig 安装到 JS 全局，提供 emit/snapshot/sessionStore/config/readTextFile/findCodexSessionPath/httpFetch/bridgeDispatch/websocketDispatch

章节来源
- [inproc_vjsx_types.v:44-90](file://src/executor/inproc_vjsx_types.v#L44-L90)
- [inproc_vjsx_runtime_session.v:11-36](file://src/executor/inproc_vjsx_runtime_session.v#L11-L36)
- [inproc_vjsx_host_api.v:18-58](file://src/executor/inproc_vjsx_host_api.v#L18-L58)
- [inproc_vjsx_host_session_store_api.v:7-136](file://src/executor/inproc_vjsx_host_session_store_api.v#L7-L136)

## 架构总览
VJSX 以“嵌入式模式”运行，无需外部 PHP worker；HTTP/WebSocket Upstream 由 vhttpd 直接分发至在进程内的 QuickJS 实例。

```mermaid
sequenceDiagram
participant Client as "客户端"
participant HTTP as "HTTP 路由"
participant Exec as "InProcVjsxExecutor"
participant Pool as "Lane 池"
participant Host as "VjsxLaneHost"
participant JS as "JS 应用"
participant Store as "MemoryStateStore"
Client->>HTTP : "GET /hello"
HTTP->>Exec : "dispatch_http(...)"
Exec->>Pool : "select_next_lane()"
Pool-->>Exec : "lane(laneId)"
Exec->>Host : "call_entry('http', ctx)"
Host->>JS : "resolve & call handler"
JS-->>Host : "response"
Host-->>Exec : "标准化响应"
Exec-->>HTTP : "WorkerResponse"
HTTP-->>Client : "HTTP 200 + body"
```

图表来源
- [inproc_vjsx_lane_pool.v:5-30](file://src/executor/inproc_vjsx_lane_pool.v#L5-L30)
- [inproc_vjsx_host_api.v:18-58](file://src/executor/inproc_vjsx_host_api.v#L18-L58)
- [inproc_vjsx_websocket_response_codec.v:23-50](file://src/executor/inproc_vjsx_websocket_response_codec.v#L23-L50)

章节来源
- [EXECUTOR_MODES.md:82-124](file://docs/EXECUTOR_MODES.md#L82-L124)
- [INPROC_VJSX_RUNBOOK.md:1-92](file://docs/INPROC_VJSX_RUNBOOK.md#L1-L92)

## 详细组件分析

### 执行器类型与状态
- VjsxRuntimeFacadeConfig：包含 app_entry/module_root/build_root/signature_*、runtime_profile/thread_count/max_requests、能力开关（fs/process/network）、WebSocket 亲和与 Actor 配置
- VjsxExecutorState：集中持有 AppFacade 引用、RuntimeFacade、会话存储、Lane/Host/Worker 列表、RR 索引、WebSocket 亲和/Actor 映射、邮箱与唤醒表、源码签名探测与启动钩子状态
- InProcVjsxExecutor：对外暴露 provider_name/kind_name，持有 state 指针

```mermaid
classDiagram
class VjsxRuntimeFacadeConfig {
+string app_entry
+string module_root
+string build_root
+string signature_root
+[]string signature_include
+[]string signature_exclude
+string runtime_profile
+int thread_count
+int max_requests
+bool enable_fs
+bool enable_process
+bool enable_network
+bool enable_item_render_streams
+WebSocketAffinityConfig websocket_affinity
+WebSocketActorConfig websocket_actor
}
class VjsxExecutorState {
-AppFacade app_ref
-VjsxRuntimeFacade facade
-MemoryStateStore session_store
-[]VjsxExecutionLane lanes
-[]VjsxLaneHost hosts
-[]VjsxLaneWorker lane_workers
-int rr_index
-map[string]string websocket_affinity_lane_by_key
-map[string]int websocket_affinity_ref_count_by_key
-map[string]string websocket_connection_lane_by_id
-map[string]string websocket_connection_affinity_key_by_id
-map[string]string websocket_connection_actor_key_by_id
-map[string]string websocket_connection_actor_class_by_id
-map[string][]InProcVjsxWebSocketTask websocket_mailbox_by_key
-[]string websocket_mailbox_pending_keys
-map[string]bool websocket_mailbox_running_by_key
-map[string]VjsxLaneWakeup lane_wakeup_by_id
-string cached_source_probe
-string cached_source_signature
-bool signature_refresh_started
-bool signature_refresh_stop
-i64 signature_last_checked_at
-i64 signature_last_probe_at
-i64 signature_pending_since
-string warmup_source_signature
-bool warmup_running
-bool warmup_completed
-string warmup_last_error
-string app_startup_source_signature
-bool app_startup_running
-bool app_startup_completed
-string app_startup_last_error
}
class InProcVjsxExecutor {
+string provider_name = "vjsx"
+string kind_name = "vjsx"
-&VjsxExecutorState state
}
InProcVjsxExecutor --> VjsxExecutorState : "持有"
```

图表来源
- [inproc_vjsx_types.v:7-90](file://src/executor/inproc_vjsx_types.v#L7-L90)

章节来源
- [inproc_vjsx_types.v:7-90](file://src/executor/inproc_vjsx_types.v#L7-L90)

### 生命周期与初始化
- new_inproc_vjsx_executor：根据 thread_count 创建 Lane 与对应 Host/Worker；初始化签名探测与启动钩子状态；注册内存态会话存储
- remember_app：保存 AppFacade 引用，供 snapshot/emit 使用

章节来源
- [inproc_vjsx_lifecycle.v:16-59](file://src/executor/inproc_vjsx_lifecycle.v#L16-L59)

### 运行时会话与入口解析
- RuntimeSessionFactory：依据 runtime_profile 选择 script 或 node 模式，设置 fs_roots、process_args、asset_root
- VjsxLaneHost：封装 session/context，提供 call_handler/call_global/call_entry 等方法；入口解析优先模块导出（default/别名），回退到全局函数

章节来源
- [inproc_vjsx_runtime_session.v:11-36](file://src/executor/inproc_vjsx_runtime_session.v#L11-L36)
- [inproc_vjsx_host_api.v:18-58](file://src/executor/inproc_vjsx_host_api.v#L18-L58)

### 线程模型与 Lane 池
- select_next_lane：轮询选择 inflight=0 且 healthy/dirty 可用的 Lane，并增加 inflight
- acquire_next_lane/acquire_lane_by_id：带超时重试的 Lane 获取，避免忙等
- release_lane：处理完成后减少 inflight，并尝试调度待处理的 WebSocket 邮箱

```mermaid
flowchart TD
Start(["进入 acquire"]) --> CheckState{"state 存在?"}
CheckState --> |否| ErrState["返回状态缺失错误"]
CheckState --> |是| TryPick["select_next_lane()"]
TryPick --> PickOK{"是否选到 Lane?"}
PickOK --> |是| ReturnLane["返回 Lane"]
PickOK --> |否| Timeout{"剩余时间<=0?"}
Timeout --> |是| ErrNoLane["返回无可用的 Lane"]
Timeout --> |否| Sleep["sleep 固定周期"] --> TryPick
```

图表来源
- [inproc_vjsx_lane_pool.v:83-124](file://src/executor/inproc_vjsx_lane_pool.v#L83-L124)

章节来源
- [inproc_vjsx_lane_pool.v:5-144](file://src/executor/inproc_vjsx_lane_pool.v#L5-L144)

### 宿主 API 与 JS Facade
- globalThis.vhttpdHost：统一宿主能力入口，包括 emit/snapshot/sessionStore/config/readTextFile/findCodexSessionPath/httpFetch/mail/bridgeDispatch/websocketDispatch
- ctx.runtime：只读执行元数据与方法（now/log/warn/error/emit/snapshot/readTextFile/findCodexSessionPath/httpFetch/bridgeDispatch/websocketDispatch）
- 入口解析顺序：export default > export const handle > globalThis.__vhttpd_handle

章节来源
- [VJSX_FACADE_REFERENCE.md:1-280](file://docs/VJSX_FACADE_REFERENCE.md#L1-L280)
- [inproc_vjsx_host_api.v:18-58](file://src/executor/inproc_vjsx_host_api.v#L18-L58)

### MCP 工具和 PollyDB

v2 配置中使用 `kind = "mcp"` 的 adapter，将 `/mcp` 路由到 VJSX engine。
仅配置 MCP 的监听器也会加载该 engine 声明的 DB 资源。混用 HTTP 路由时，MCP 使用该监听器的主执行器，建议把两种入口放在同一模块中。

```toml
[resources.db.tasks]
kind = "pgsql"
host = "127.0.0.1"
port = 15432
username = "agentmail"
database = "agentmail"
pool_size = 2
options = {socket = "./db.sock", pool_name = "tasks"}

[engines.tasks]
kind = "vjsx"
entry = "./app.mts"
runtime_profile = "node"
thread_count = 1
resources = ["resource:db/tasks"]

[adapters.tasks]
kind = "mcp"
engine = "engine:tasks"

[[pipelines]]
id = "tasks"
ingress = "listener:web"
match.paths = ["/mcp"]
egress = "adapter:tasks"
```

需要单独声明 HTTP listener `web`。用 `make build WITH_DB=1` 构建，启动 pollyd 并为 libpq 配置私有 PGPASSFILE。PollyDB 通过 PostgreSQL 协议接入现有连接池。工具可直接使用 `ctx.runtime.db.query`、`execute` 和 `transaction`。传入字符串参数数组，使用 `$1` 等占位符。事务回调里的所有操作都使用同一个 tx，外部投递应在提交之后执行。

```js
export function mcp(ctx) {
  return {
    serverInfo: {name: "tasks", version: "1.0.0"},
    tools: {
      task_get: {
        description: "按 ID 读取任务",
        inputSchema: {
          type: "object", required: ["id"],
          properties: {id: {type: "string"}}
        },
        async call(args, ctx) {
          if (typeof args.id !== "string") throw Error("Invalid id")
          return (await ctx.runtime.db.query("SELECT id,state FROM tasks WHERE id=$1", [args.id])).rows
        }
      }
    }
  }
}
```

原生入口负责会话和 JSON-RPC。VJSX 支持 initialize、通知确认、ping、tools/list 和 tools/call。
工具回调自行校验参数，返回可序列化的值，异常默认只传递通用错误。可用异常的 publicMessage 显式提供适合公开的说明。
普通 HTTP 请求不能通过请求头进入 MCP 分派。启用邮件时还需设置 enable_network 和邮箱应用变量。

在 app.json 的 variables 中声明 `"mcp_bearer_sha256": {"required":true, "secret":true}`，并通过应用变量设置高熵 Token 的 SHA-256 小写十六进制摘要，即可要求 GET、POST 和 DELETE 都携带 Bearer Token。轮换摘要后新请求立即使用新值。

需要独立客户端凭据的应用可声明 `"mcp_managed_access":{"default":"true"}`。声明存在即启用，优先于共享摘要。未声明任一模式时由应用自行控制访问。

- 在受信任的本机管理路由中调用 `JSON.parse(vhttpdHost.managedAccess(op, ctx.header("authorization") || "", JSON.stringify(fields)))`。fields 是字符串到字符串的映射。应用负责限制来源、校验邮箱和服务器参数，避免将管理操作暴露为 MCP 工具。
- status 返回初始化状态。首次 claim 接受 Bearer 加 32 字节随机密钥的十六进制编码，原子绑定管理员。view 返回 owner、principal、settings、configured 和脱敏的客户端列表。按请求读取 principal，在业务查询中限定资源归属。
- 管理员可用 issue 传 name，用 rotate 或 revoke 传 id。签发和轮换只返回一次明文 token。会话绑定凭据，每次请求重新鉴权，托管模式禁用 GET 事件流。
- settings 可以单独提交 contacts JSON 字符串，或提交整组 mail_address、mail_password 和 mail_{smtp,imap}_{host,port,tls}。更改连接时必须重输密码。此模式下 Mail Host 从当前安装实例读取配置。密码保存在权限为 0600 的本机状态文件内，未加密，view 不返回密码或令牌摘要。

### 按工作区管理访问权限

同时声明 `mcp_managed_access` 与 `managed_workspaces` 可启用托管模式。用 `make build WITH_DB=1 WITH_VAULT=1` 编译，需要 libsodium。每个安装独占一个受保护的 `VHTTPD_WORKSPACE_DIR` 绝对路径。其下的 master.key 保存 32 字节随机密钥的十六进制文本，权限设为 0600。不要将该目录打入组件包。宿主使用 XChaCha20-Poly1305 加密工作区管理状态，并将安装和工作区标识绑定到密文。附件和应用数据库不在加密范围内。

调用 `JSON.parse(vhttpdHost.managedAccess(op, authorization, JSON.stringify(input)))`。status 返回 hosted 标记。宿主以 64 位小写十六进制随机邀请码的前 24 位作为工作区 ID，invites/ID 存放该码的 SHA-256 十六进制摘要。claim 需要 `{invite}` 和浏览器独立生成的 `Bearer ws_<ID>_<64 位随机十六进制串>`。login 用该密钥换取临时 token。view 返回经过认证的 workspace_id 和 principal，logout 撤销当前临时令牌。所有者会话支持 issue、rotate、revoke 和 settings。工作区密钥本身不能访问 MCP。使用方仍需为 HTTP 入口实施来源检查和访问控制，数据库查询只能使用认证结果确定作用域。

托管模式每次调用异步 mail 方法均须将请求的 Authorization 值作为额外的最后一个参数传入，例如 `await vhttpdHost.mail.list({}, ctx.header("authorization"))`。宿主重新校验令牌，按工作区选择凭据及附件目录。不要把令牌放在邮件内容或全局状态中。未声明 managed_workspaces 的应用继续使用原来的参数。

### 工作区配额、审计和订阅

托管应用可以通过应用清单的变量默认值声明策略。宿主忽略用户提交的限额，不读取同名用户设置。

| 声明 | 作用 |
| --- | --- |
| managed_request_limit | 开启托管入口保护，限制同一来源每个自然分钟的请求数。非回环地址需使用 TLS。超过限额返回 429 与 Retry-After。 |
| managed_public_host | 限制 HTTPS Host 和浏览器 Origin。 |
| managed_sensitive_path、managed_sensitive_limit | 为指定路径设置独立的每分钟上限。 |
| managed_blob_bytes | 对工作区已有文件和新写入统一计算物理存储。重复内容只计一次。 |
| managed_daily_limit | 通过 managedAccess 的 consume 操作原子预留，按 UTC 日期重置。由应用决定在哪个业务操作前预留。 |
| managed_job_seconds | 订阅的运行间隔。由 app_startup 注册 VJSX 定时任务并主动领取。 |
| vjsx_job_entry | 可选，填写入口文件名，例如 `app.mts`。匹配的引擎在原有前台通道之外分配一个专供定时任务的通道。留空时维持原调度。 |
| vjsx_queue_timeout_ms | HTTP 和 MCP 等待 VJSX 执行通道的上限，取值 1 到 60000 毫秒。默认 1000。 |

工作区所有者通过 report 查看用量、订阅状态和最近 200 条审计记录。subscribe 接受字符串 enabled。已登录的调用方可调用 audit 记录 action 和 outcome，主体由宿主从凭据解析。只使用固定事件名，不把用户文本、地址、密钥或邮件原文放入日志。滚动记录不替代独立的审计归档。

受信任的应用定时任务使用 job_next 领取一个到期工作区，返回 workspace_id、mailbox 和 lease。只允许在应用内部将 `Job <workspace_id>` 传给 mail.list 和 mail.read。该值不能用于 HTTP 或 MCP 登录。调用 job_finish 并提供 id、原 lease 和 result（ok 或 error）以记录完成时间和退避状态。不要将宿主操作名从外部请求直接转发。

监控的 HTTP capacity、occupied、inflight 和 usable 只统计前台通道。通道明细保留 scheduled，便于判断后台任务是否正在执行。调度器释放通道后要同时通知池中的等待者。仅通知任务提交者会让排队请求一直等到其他请求释放通道或排队截止。详见[复现与实测](../vjsx-scheduled-lane-benchmark.md)。

启用独立调度后，后台与前台使用不同的 JS 堆。模块级变量和初始化标记各自独立，跨通道一致性应以持久化状态为准。把网络请求放在临界区外。仅当需要与前台互斥时，在定时任务内调用 `vhttpdHost.jobCommit("try")`。若前台繁忙或已有 HTTP 排队，返回 false，任务应异步退让并限制重试时间。成功后执行短事务，在 finally 中调用 `jobCommit("leave")`。退出任务时宿主也会释放占用。互斥只覆盖同一执行器，不能代替数据库事务或跨进程锁。

托管收信示例中，在提交前用 `managedAccess("job_validate", "", JSON.stringify({id, lease, mailbox}))` 复查工作区、订阅和邮箱，并在事务内重新检查邮件是否已被手动导入。过期任务丢弃本次结果。只有新增消息提交成功后才发布 MCP 通知。

通用离线文件工具可用 `make test-vault-stream` 构建并验证。调用 `bin/vault-stream seal KEY INPUT NEW_OUTPUT` 或 `bin/vault-stream open KEY INPUT NEW_OUTPUT`。密钥为单独的 32 字节随机数的十六进制文本，权限 0600。使用 libsodium secretstream 分块加密，调用方应在私有临时目录中解密并等待成功退出后再使用结果。

### 邮件宿主 API

`globalThis.vhttpdHost.mail` 的四个方法均返回 Promise。应用须启用 `enable_network`，并通过应用变量或 `mail` 凭据配置邮箱。发送使用 SMTP，查询和读取使用 IMAP 的 `INBOX`。

| 调用 | 参数 | Promise 成功值 |
| --- | --- | --- |
| `mail.send(options)` | `to` 为收件地址字符串或字符串数组，单个字符串可用逗号或分号分隔多个地址。必填的 `subject` 和 `text` 均为字符串，主题最多 4096 字节。可选的 `headers` 为字符串键值对象，可传入 `In-Reply-To` 和 `References`。宿主保留 `From`、`To`、`Cc`、`Bcc`、`Date`、`Subject`、`Message-ID`、`MIME-Version`、`Content-Type` 和 `Content-Transfer-Encoding`。 | `{ message_id: string }`，表示 SMTP 服务器已接受邮件。 |
| `mail.list(options?)` | 可省略参数，也可传入 `null` 或 `undefined`。可选的 `limit` 为 1 到 200 的整数，默认 20。可选的 `unseen_only` 为布尔值，默认 `false`。 | 邮件摘要数组，按 UID 降序排列。 |
| `mail.search(query, options?)` | IMAP 搜索条件字符串，例如 `UNSEEN` 或 `FROM "alice@example.com"`。条件去除首尾空白后须非空，最多 4096 字节，且不能含控制字符。 | 匹配的邮件摘要数组，按 UID 降序排列。 |
| `mail.read(uid, options?)` | 1 到 4294967295 的整数 UID，可从摘要中取得。 | 邮件详情对象。读取正文时保留邮件原有的已读状态。 |

按 UID 增量收取时，首次调用 `mail.list({uid_after:0,limit:200})`。此模式不可与 `unseen_only:true` 合用。返回对象包含升序的 `items`、邮箱世代 `uid_validity`、本轮固定上界 `uid_until` 以及本页安全处理后可保存的 `uid_after`。正文用 `mail.read(uid,{uid_validity})` 读取，邮箱世代变化时会拒绝旧 UID。

下一页传入上次的三个 UID 字段。两端相等表示本轮完成，下轮只传 `uid_after` 和 `uid_validity`，让宿主重新获取上界。世代变更时宿主从头扫描，应用需按返回的世代隔离检查点并按 Message-ID 核对重复邮件。缺少 `UIDVALIDITY`、搜索失败或抓取不完整时请求失败，不能推进检查点。旧版不传 `uid_after` 的调用仍返回降序数组。

通常宿主以 `EXAMINE` 返回的 `UIDNEXT - 1` 为本轮上界。如果 `UIDNEXT` 缺失或为 0，宿主在本轮第一页通过 `UID SEARCH UID <下一编号>:*` 查找比检查点更新的邮件，取其中最大 UID 作为上界，并复用搜索结果读取第一页。后续页沿用已保存的 `uid_until`，期间新增的邮件留给下一轮。若没有更新的 UID，即使旧邮件已删除，也保持当前检查点。

附件功能需要 `enable_fs = true` 和 app.json 变量声明 `"mail_attachments":{"default":"true"}`。发送和收信还需要网络权限。以下接口由受信任的应用代码调用，应用必须先验证文件归属和访问权限，不应允许外部调用方直接指定存储摘要。

| 方法 | 用途 |
| --- | --- |
| `await mail.storeAttachment({filename, content_type, data_base64})` | 校验文件名和标准 Base64，在安装实例私有目录写入不可变内容，返回 filename、content_type、size 和 sha256。 |
| `await mail.send({...message, attachments:[file]})` | 传入已保存的描述对象，发送前复验摘要，构建 multipart/mixed。 |
| `await mail.read(uid,{include_attachments:true})` | 在解析邮件时提取附件并返回描述数组 attachments。默认不落盘。attachment_error 为 attachment_limit 表示超限，为 invalid_mime 表示无法解析多段邮件。 |
| `await mail.readAttachment(file.sha256)` | 校验本地内容，返回 data_base64。无路径参数。 |

每封最多 8 个附件，每个文件最多 5 MiB，合计最多 10 MiB。文件按内容去重，文件名仅用于显示和 MIME 头。备份时同时保留私有 blobs 目录。未内置清理、加密和恶意内容检测。

三个收信方法都接受可选的 `options.imap_id`。应用传入客户端名称和版本，宿主在认证后、打开收件箱前发送 IMAP ID。设置 `host` 时仅在配置的 IMAP 主机匹配时发送，主机名不会写进 ID。省略 `imap_id` 时不发 ID。字段为 1 到 255 字节的非空可打印 ASCII 字符串，不允许双引号或反斜杠。每次调用独立建连，读取正文也要传入相同选项。

```js
const options = {imap_id: {name: "AgentMail", version: "0.4.1", host: "imap.163.com"}}
const messages = await vhttpdHost.mail.list({...options, limit: 20})
if (messages.length) await vhttpdHost.mail.read(messages[0].uid, options)
```

摘要包含 `uid`（数字）以及 `from`、`subject`、`date`、`message_id`、`in_reply_to`（字符串）。详情另有 `to`（字符串数组）、`references` 和 `text`（字符串）。没有匹配邮件时，`list` 和 `search` 返回空数组。

摘要和详情的 `date_unix` 是按邮件 Date 时区解析的 Unix 秒数，解析失败返回 0。发件方可自行指定 Date，不能将它用作消费游标。同步方法 `mail.cleanText(text)` 过滤常见退订和带令牌的链接、引用行和回复分隔符，保留普通链接。清洗是启发式的，业务尾签由应用自行处理。

发送回复时可提供 `in_reply_to`（带尖括号的父邮件 ID）和 `references`（按时间排列的 ID 数组）。宿主验证格式、去重、追加父 ID 并限制头长度。请勿同时手写同名 headers。

Promise 拒绝时，`error.message` 是稳定的错误码，`error.name` 表示错误类型。

| `error.message` | `error.name` | 含义 |
| --- | --- | --- |
| `invalid_mail_request` | `TypeError` | 参数的数量、类型或内容无效。 |
| `network_disabled` | `Error` | 应用未启用网络。 |
| `mail_config_missing` | `Error` | 缺少当前操作必需的邮箱配置。 |
| `invalid_mail_config` | `Error` | 邮箱配置值无效。 |
| `mail_smtp_failed` | `Error` | SMTP 连接、认证或发送失败。 |
| `mail_imap_failed` | `Error` | IMAP 连接、认证或命令失败。 |
| `mail_message_not_found` | `Error` | 指定的 UID 不在收件箱中。 |
| `mail_timeout` | `TimeoutError` | 邮件操作超过 `mail_timeout_ms`，默认 10000 毫秒。SMTP 服务器可能已在超时前接收邮件。 |
| `mail_busy` | `Error` | 当前 lane 已有 16 个正在执行的邮件 worker。 |
| `mail_unavailable` | `Error` 或 `SessionClosedError` | 运行时无法接受新操作，或会话已关闭。 |

```js
const mail = globalThis.vhttpdHost.mail

try {
  const recent = await mail.list({ limit: 5, unseen_only: true })
  const matches = await mail.search('FROM "alice@example.com"')
  const latest = recent[0] ?? matches[0]
  if (latest) {
    const message = await mail.read(latest.uid)
    console.log(message.subject)
  }

  const sent = await mail.send({
    to: 'alice@example.com',
    subject: '收到',
    text: '谢谢，我已收到你的邮件。'
  })
  console.log(sent.message_id)
} catch (error) {
  console.error(error.name, error.message)
}
```

### 事件与快照
- emit：从 JS 侧触发结构化事件，自动附加 lane/request/trace/method/path/executor/provider 等维度
- snapshot：支持按 scope(kind=lane/all_lanes/other_lanes) 聚合应用/运行时快照，或返回当前应用 admin 快照

章节来源
- [inproc_vjsx_host_runtime_api.v:6-137](file://src/executor/inproc_vjsx_host_runtime_api.v#L6-L137)

### 文件系统与 Codex 会话定位
- readTextFile/findCodexSessionPath：受 enable_fs 开关保护，读取文本文件或查找 Codex 会话路径

章节来源
- [inproc_vjsx_host_fs_api.v:1-57](file://src/executor/inproc_vjsx_host_fs_api.v#L1-L57)

### 会话存储（进程内 KV）
- sessionStore：支持 get/set/patch/delete/exists/keys，namespace:key 全键，支持 TTL 与 CAS 操作，返回 JSON 编码的统一响应

章节来源
- [inproc_vjsx_host_session_store_api.v:7-136](file://src/executor/inproc_vjsx_host_session_store_api.v#L7-L136)

### WebSocket 编解码与上游
- websocket_upstream_from_js_value：将 JS 返回值规范化为内部 WorkerWebSocketUpstreamDispatchResponse，含 handled/commands/status/headers/body

章节来源
- [inproc_vjsx_websocket_response_codec.v:1-50](file://src/executor/inproc_vjsx_websocket_response_codec.v#L1-L50)

## 依赖关系分析
- 执行器对 vjsx 库的依赖：Context/RuntimeSession/ScriptModule 等
- 对 state_store 的依赖：进程内 KV 存储
- 对 upstream.transport 的依赖：WebSocket 上游命令与响应类型
- 对 config 的依赖：WebSocket 亲和/Actor 配置项

```mermaid
graph LR
Types["inproc_vjsx_types.v"] --> Lifecycle["inproc_vjsx_lifecycle.v"]
Types --> Pool["inproc_vjsx_lane_pool.v"]
Types --> HostAPI["inproc_vjsx_host_api.v"]
HostAPI --> HostFS["inproc_vjsx_host_fs_api.v"]
HostAPI --> HostRuntime["inproc_vjsx_host_runtime_api.v"]
HostAPI --> HostStore["inproc_vjsx_host_session_store_api.v"]
Pool --> Lifecycle
Runtime["inproc_vjsx_runtime_session.v"] --> HostAPI
Codec["inproc_vjsx_websocket_response_codec.v"] --> HostAPI
```

图表来源
- [inproc_vjsx_types.v:1-90](file://src/executor/inproc_vjsx_types.v#L1-L90)
- [inproc_vjsx_lifecycle.v:16-59](file://src/executor/inproc_vjsx_lifecycle.v#L16-L59)
- [inproc_vjsx_lane_pool.v:5-30](file://src/executor/inproc_vjsx_lane_pool.v#L5-L30)
- [inproc_vjsx_runtime_session.v:11-36](file://src/executor/inproc_vjsx_runtime_session.v#L11-L36)
- [inproc_vjsx_host_api.v:18-58](file://src/executor/inproc_vjsx_host_api.v#L18-L58)
- [inproc_vjsx_host_fs_api.v:1-57](file://src/executor/inproc_vjsx_host_fs_api.v#L1-L57)
- [inproc_vjsx_host_runtime_api.v:6-137](file://src/executor/inproc_vjsx_host_runtime_api.v#L6-L137)
- [inproc_vjsx_host_session_store_api.v:7-136](file://src/executor/inproc_vjsx_host_session_store_api.v#L7-L136)
- [inproc_vjsx_websocket_response_codec.v:1-50](file://src/executor/inproc_vjsx_websocket_response_codec.v#L1-L50)

章节来源
- [PROTOCOL_PIPELINE_IMPLEMENTATION_PLAN.md:1037-1113](file://docs/PROTOCOL_PIPELINE_IMPLEMENTATION_PLAN.md#L1037-L1113)

## 性能与资源管理
- 线程模型：thread_count 决定 Lane 数量；每个 Lane 对应一个 QuickJS RuntimeSession；RR 调度降低热点；inflight 计数防止过载
- 超时等待：acquire_next_lane 支持毫秒级轮询等待，避免忙等
- 资源释放：VjsxLaneHost.destroy 关闭 session/module_binding 并清理临时目录
- 构建缓存：transpile 产物写入系统临时目录，避免污染源码树
- 运行画像：script/node 两种 profile，便于诊断缺失模块与行为差异

章节来源
- [inproc_vjsx_lane_pool.v:83-124](file://src/executor/inproc_vjsx_lane_pool.v#L83-L124)
- [inproc_vjsx_runtime_session.v:11-36](file://src/executor/inproc_vjsx_runtime_session.v#L11-L36)
- [INPROC_VJSX_RUNBOOK.md:54-66](file://docs/INPROC_VJSX_RUNBOOK.md#L54-L66)

## 安全与权限控制
- 能力开关：enable_fs/enable_process/enable_network 控制 JS 侧能力面
- 文件系统访问：readTextFile/findCodexSessionPath 仅在 enable_fs=true 时生效
- 会话隔离：sessionStore 基于 namespace:key 命名空间隔离
- 输入校验：sessionStore 严格校验 namespace/key/op 字段，非法请求返回错误码
- 进程边界：vjsx 模式禁用 worker 自启动与 worker sockets，缩小攻击面

章节来源
- [inproc_vjsx_types.v:7-24](file://src/executor/inproc_vjsx_types.v#L7-L24)
- [inproc_vjsx_host_fs_api.v:1-57](file://src/executor/inproc_vjsx_host_fs_api.v#L1-L57)
- [inproc_vjsx_host_session_store_api.v:7-136](file://src/executor/inproc_vjsx_host_session_store_api.v#L7-L136)
- [EXECUTOR_MODES.md:115-124](file://docs/EXECUTOR_MODES.md#L115-L124)

## 开发指南与最佳实践
- 入口约定：优先使用 export default；其次 export const handle；最后 globalThis.__vhttpd_handle
- 请求上下文：使用 ctx.method/path/query/headers/body 及 helpers（queryParam/jsonBody/isJson 等）
- 响应构造：使用 ctx.json/text/html/send/reply 与语义化 helper（ok/created/noContent/badRequest/notFound/problem）
- 运行时能力：ctx.runtime.log/warn/error/emit/snapshot/httpFetch/bridgeDispatch/websocketDispatch
- 宿主能力：globalThis.vhttpdHost.sessionStore 进行跨请求/跨 Lane 的轻量状态共享
- 调试技巧：结合 Admin Plane 事件日志与 runtime.snapshot；使用 ctx.runtime.emit 输出结构化指标
- 性能优化：合理设置 thread_count；利用 sessionStore 做短 TTL 缓存；避免阻塞调用；按需启用网络/文件能力

章节来源
- [VJSX_FACADE_REFERENCE.md:1-280](file://docs/VJSX_FACADE_REFERENCE.md#L1-L280)
- [08-vjsx-intro.md:94-236](file://articles/08-vjsx-intro.md#L94-L236)
- [INPROC_VJSX_RUNBOOK.md:54-66](file://docs/INPROC_VJSX_RUNBOOK.md#L54-L66)

## 故障排查
- 无法找到入口：确认模块导出或全局函数名符合约定
- 无可用 Lane：检查 thread_count 与并发负载；关注 inflight 与 healthy/dirty 标记
- 会话读写失败：检查 namespace/key 是否为空；op 是否合法；TTL/CAS 条件是否满足
- 文件读取为空：确认 enable_fs 已开启且路径可达
- WebSocket 上游未处理：检查返回值规范化是否符合 expected shape

章节来源
- [inproc_vjsx_lane_pool.v:5-30](file://src/executor/inproc_vjsx_lane_pool.v#L5-L30)
- [inproc_vjsx_host_session_store_api.v:7-136](file://src/executor/inproc_vjsx_host_session_store_api.v#L7-L136)
- [inproc_vjsx_host_fs_api.v:1-57](file://src/executor/inproc_vjsx_host_fs_api.v#L1-L57)
- [inproc_vjsx_websocket_response_codec.v:23-50](file://src/executor/inproc_vjsx_websocket_response_codec.v#L23-L50)

## 结论
VJSX 嵌入式执行器以“Lane + Host + Worker”的清晰分层，提供了高性能、低耦合的 TS/JS 执行环境。通过严格的宿主 API 与能力开关，兼顾了易用性与安全性；配合进程内会话存储与结构化事件/快照，形成完整的开发与运维闭环。建议在网关/中间件/协议适配等“薄逻辑层”场景优先采用 vjsx，复杂业务则与 PHP 协同工作。

## MCP 资源订阅与只读等待

在 `mcp(ctx)` 返回值中提供 `resources`，即可声明 MCP 资源订阅能力。三个回调均可异步执行。

- `list()` 只列出当前调用者可见的资源描述。
- `read(uri)` 校验访问权限并返回可序列化为 JSON 的数据。
- `key(uri)` 校验访问权限后生成内部事件键。键应包含租户、主体和资源范围，最长 512 字节。不要使用令牌作为键。

应用在数据事务提交成功后调用 `globalThis.vhttpdHost.mcpEvent("publish", key)`。同一执行器的定时任务和请求可共享信号。每个 MCP 会话最多订阅 32 个 URI。客户端通过同一会话的 GET 流接收 `notifications/resources/updated`，再调用 `resources/read`。通知可能合并，执行器重启后需要重订阅并从持久化数据补读。

只读工具可额外实现 `wait(args, ctx)`，返回 `{key, ms}`，并提供 `empty(value)` 判断结果是否为空。VJSX 在第一次读取前记录版本。首次结果为空时 vhttpd 释放 VJSX 执行通道，等待信号变化或超时后重新鉴权，再执行一次读取。等待上限为 60000 毫秒，每个执行器最多同时等待 64 个请求。工具应单独校验参数，且 `call` 必须允许重复读取。发信、扣款和确认消费等操作不能使用此机制。
