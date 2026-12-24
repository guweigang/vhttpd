---
description: 定义基于 vhttpd 通用多会话鉴权 Relay 底座与 examples/vxcloud 可安装插件的微信云服务架构、协议规范与分阶段实施计划。
status: in-progress
tags:
  - vxcloud
  - relay
  - workbench
  - wechat-cloud
  - multi-tenant
  - plugin
title: vxcloud 架构设计与通用鉴权 Relay 平台方案
updated: 2026-12-24
---
# vxcloud 架构设计与通用鉴权 Relay 平台方案

> [!IMPORTANT]
> 本方案严格遵循两个前提：
> 1. **零破坏现有生产服务**：现有 [examples/wechat-cloud-functions](../examples/wechat-cloud-functions/README.md) 单应用微信云服务、`wcf_*` 表结构、小程序前端 SDK 与 Workbench 既有 SSH 部署流程 100% 保持兼容。
> 2. **通用底座与业务插件彻底解耦**：`vhttpd` 与 Workbench 只新增**通用的多会话动态鉴权 Relay 与非 SSH 远端目标协议**，不包含任何 `vxcloud` 或微信专属逻辑；`vxcloud` 作为标准可安装应用插件位于 `examples/vxcloud/`。

## 1. 背景与定位

面向外部邀测开发者提供微信小程序云服务（函数托管、JSONB 文档数据库、云存储、环境变量与真机 Takeover 断点联调），核心解决三个问题：

1. **多租户承载模型**：避免“一小程序一 `vhttpd` 进程”的长尾资源空耗，也避免频繁修改宿主 `vhttpd.toml` 触发全进程重启；采用**共享 `vhttpd` 数据面池 + 不可变 Release 指针零停机切换**。
2. **双角色使用 Workbench 的边界**：
   - **运营者 / 站长**：持有服务器 SSH，使用 Workbench 现有 [独立应用安装](../desktop/APP-INSTALLATION.md) 流程安装、配置和升级 `vxcloud` 插件，并在宿主 `vhttpd.toml` 一次性开启 Relay Hub 与 PostgreSQL 资源。
   - **邀测开发者**：不持有宿主机 SSH 权限；在 `vxcloud` 控制台凭邀请码注册、创建环境并生成 Access Token 后，使用通用 Workbench 新增的 **Relay（Token 鉴权）远端目标** 连接，完成本地云函数打包预览 Diff、零停机部署、一键回滚、应用变量/凭据管理、日志查看和真机 Takeover 联调。
3. **存储栈与演进路径**：首期锁定 PostgreSQL（JSONB + GIN 索引），先面向邀测落地完整闭环；架构上预留向公测强沙箱（DB/Storage 下沉宿主层 + SSRF 私网拦截 + S3 存储后端）和租户虚拟运维终端（Over Relay / 可选薄 SSH 入口）的演进接口。

## 2. 总体拓扑

```mermaid
flowchart LR
  Operator["站长 (Workbench · SSH)"] -->|"安装/升级插件 & 宿主配置"| Host["vhttpd 宿主运行环境"]
  Dev["邀测开发者 (Workbench · Relay)"] -->|"WSS + Bearer PAT"| Hub["vhttpd 通用多会话鉴权 Relay Hub"]
  MP["微信小程序 (client/vhttpd.js)"] -->|"HTTPS /v1/<env_id>/*"| DataPlane["vxcloud 多租户数据面"]

  subgraph Host["vhttpd 宿主运行环境 (PGSQL + HTTPS 网关 + Relay Hub)"]
    Hub -->|"受信任身份 metadata + 路由"| Plugin
    subgraph Plugin["examples/vxcloud 标准应用插件"]
      DataPlane
      Console["邀测 Web 控制台 (/console, /api/console)"]
      RelayRPC["Workbench Remote Relay 服务端"]
    end
  end

  Plugin --> PG[("PostgreSQL (wcp_* + wcf_*)")]
  Plugin --> FS[("版本目录 releases/ & 存储目录 storage/")]
```

## 3. 模块一：`vhttpd` 通用 Relay 底座增强

对照 [vhttpd Protocol Pipeline and Relay Architecture](./PROTOCOL_PIPELINE_RELAY_ARCHITECTURE.md) 与现有源码，需要补齐 4 项完全通用的基础设施能力（全部向后兼容既有单点静态 Token Relay）：

### 3.1 多会话 Hub 承载（`multi_session`）

- **现状**：`src/relay/carrier_registry.v` 的 `owner.bindings` 以 `relay_id` 为唯一键，同一 Hub 后连的客户端会覆盖前一个绑定。
- **改造**：
  - 在 `[relays.<id>]` 增加 `multi_session` 布尔配置（或在启用动态鉴权 `auth_adapter` 时自动启用多会话）；
  - `CarrierRegistry` 新增按 `carrier_id` 索引的多路并发绑定表（保留原有 `relay_id` 单绑定 API 不变）；
  - 每个连接持有独立 `&CarrierBinding`，断开时仅解绑自身，互不干扰。

### 3.2 可插拔动态 Token 鉴权

- **配置**：`[relays.<id>]` 新增可选字段 `auth_adapter`（例如 `auth_adapter = "adapter:vxcloud_relay_auth"`）与 `auth_route`（默认 `relay/auth`）。
- **握手流程**：
  1. 客户端发起 WebSocket 升级（推荐 `Authorization: Bearer <token>`）或发送 `hello` 帧（`metadata["token"]`）；
  2. 若配置了 `auth_adapter`，`vhttpd` 在接纳会话前调用该 `http-handler` 适配器进行校验，传入 `{ relay_id, carrier_id, token, remote_addr, path, headers }`；
  3. 鉴权通过后返回 `{ ok: true, principal_id, scopes?, metadata? }`，失败则拒绝注册并回 `error` 帧断开；
  4. `vhttpd` 将受信任的 `auth_principal_id`、`auth_scopes`、`auth_metadata` 保存在该 `RelayWebSocketBridgeState` 会话上，并在后续转发每个入站帧时**强制覆写**到 `exchange.metadata` 与内部 HTTP 头（`x-vhttpd-relay-principal`、`x-vhttpd-relay-scopes`、`x-vhttpd-relay-carrier-id`），彻底杜绝客户端伪造。

### 3.3 Relay Pipeline 支持分发至 `http-handler`

- **现状**：`src/relay_pipeline_runtime.v` 仅支持 `debug-control`、`debug-http`、`db-resource`、`provider-action`、`mcp`、`mcp-upstream`。
- **改造**：在 `dispatch_relay_pipeline_adapter_egress_on_view` 新增 `adapter_plan.kind == 'http-handler'` 分支：
  - 将入站 `dispatch.Exchange` 转换为标准 `HttpLogicDispatchRequest`（`method: "POST"`、`path: "/" + frame.route`、带内部 Relay 元数据头与 `body`）；
  - 经由现有 `vjsx` / 引擎执行器处理；
  - 将响应状态码、响应头和响应体打包回 `relay-response:<exchange_id>` 帧写回当前 `carrier_id`。

### 3.4 多租约并发 Takeover

- **现状**：`src/takeover/registry.v` 仅维护单个 `lease ?Lease`，且转发按 `relay_id` 查单绑定。
- **改造**：
  - 将 `Registry` 升级为维护多个并发租约（支持按 `lease_id` 管理，按 `(app_id, account)` 与可选 `(application_id, installation_id)` 精确匹配）；
  - 同一 `(app_id, account)` 不允许重叠激活；不同 `(app_id, account)` 或不同租户环境可同时激活，互不干扰；
  - 每个租约绑定精确的 `carrier_id` 与 `CarrierDispatchPlan`，`request_takeover_relay` 向对应 `carrier_id` 投递；
  - 在多会话动态鉴权模式下，`debug-control` 启动 Takeover 前必须校验鉴权上下文对目标 `app_id`（即租户 `env_id`）的归属权。

## 4. 模块二：通用「Workbench Remote Relay 协议 v1」

跑在 `relay.WireFrame`（`open` → `relay-response`）之上，Workbench 只认这套协议与服务端返回的 `capabilities`，不感知具体业务平台：

| Route | 作用 | 核心请求 / 响应字段 |
| :--- | :--- | :--- |
| `workbench/remote/capabilities` | 能力协商与当前登录态 | 响应：`{ protocol_version: 1, mode: "managed_env" \| "vhttpd_host", deploy_kind: "directory_bundle" \| "component_bundle", principal: { id, email, name }, capabilities: ["envs", "deploy", "rollback", "vars", "logs", "takeover"] }` |
| `workbench/remote/envs.list` | 列举当前用户有权访问的环境 | 响应：`{ environments: [{ env_id, project_id, project_name, env_name, active_release_id, public_base_url, status, updated_at }] }` |
| `workbench/remote/deploy.prepare` | 上传安全受限目录包并预检 Diff | 请求：`{ env_id, source_fingerprint, files: [{ path, sha256, mode, data_base64 }] }`；响应：标准 `DeploymentPreview`（`deployment_id`, `files: [{ path, action, size }]`, `warnings`, `functions`） |
| `workbench/remote/deploy.commit` | 确认发布 staged 版本 | 请求：`{ env_id, deployment_id, note? }`；响应：`{ deployment_id, release_id, status: "completed", active_release_id }` |
| `workbench/remote/releases.list` | 查询历史发布版本 | 请求：`{ env_id, limit? }`；响应：`{ releases: [{ release_id, artifact_sha256, functions, note, active, created_at }] }` |
| `workbench/remote/deploy.rollback` | 原子回滚到历史版本 | 请求：`{ env_id, release_id }`；响应：`{ env_id, active_release_id, status: "completed" }` |
| `workbench/remote/vars.list` | 读取环境变量与凭据状态 | 请求：`{ env_id }`；响应：`{ variables: [{ key, value_preview, is_secret, configured, updated_at }] }` |
| `workbench/remote/vars.upsert` | 更新环境变量或凭据 | 请求：`{ env_id, set: [{ key, value, is_secret }], remove: [key] }`；响应：`{ ok: true }` |
| `workbench/remote/logs.query` | 查询环境运行日志 | 请求：`{ env_id, function_name?, limit?, since_ms? }`；响应：`{ logs: [...] }` |
| `debug/control` & `debug/http` | 租户级 Takeover 真机调试 | 复用现有 Takeover 帧格式，增加归属权校验 |

## 5. 模块三：`examples/vxcloud/` 标准应用插件

### 5.1 插件清单与宿主配置边界

- 提供标准 `app.json` 与 `component.toml`，符合 [独立应用安装](../desktop/APP-INSTALLATION.md) 规范（不声明 `control`/`server`/`resources`/`relays`）。
- 消费宿主环境预配的 `resource:db/vxcloud`（PostgreSQL）与 `relay:workbench`（多会话动态鉴权 Hub）。
- 平台级环境变量通过 Workbench「应用变量」注入：`VXCLOUD_MASTER_KEY`（32 字节 hex/base64，用于 AES-256-GCM 加密租户 `wx_app_secret` 与密文环境变量）、`VXCLOUD_DATA_ROOT`（版本包与对象存储根目录）、`VXCLOUD_PUBLIC_BASE_URL`、`VXCLOUD_ADMIN_TOKEN`（管理员生成邀请码）。

### 5.2 PostgreSQL Schema（`schema-vxcloud-pgsql.sql`）

- **控制面表（`wcp_*`）**：
  - `wcp_users`、`wcp_invite_codes`、`wcp_sessions`（控制台 Web 登录态）、`wcp_access_tokens`（Workbench PAT，仅存 SHA-256 哈希）
  - `wcp_projects`、`wcp_envs`（含 `wx_app_id`、`wx_app_secret_enc`、`active_release_id`、`config_json`）、`wcp_env_vars`、`wcp_releases`、`wcp_function_logs`
- **业务数据表（兼容 `wcf_*`）**：
  - 沿用 `wcf_users`、`wcf_sessions`、`wcf_documents`（JSONB + GIN）、`wcf_files`；
  - 约定 `app_id = project_id`、`env_id = env_id`，使数据主键与可更换的微信 `wx_app_id` 解耦。

### 5.3 多租户数据面与零停机发布

- 统一路径路由：`/v1/<env_id>/auth/login`、`/v1/<env_id>/functions/<name>`、`/v1/<env_id>/storage/*`（微信小程序只需配置同一个备案 HTTPS 域名，兼容现有 `client/vhttpd.js`）。
- 每次 `deploy.commit` 将校验后的函数文件写入只读不可变目录 `<VXCLOUD_DATA_ROOT>/releases/<env_id>/<release_id>/cloudfunctions/`，再事务更新 `wcp_envs.active_release_id`。
- 数据面按 `(env_id, release_id)` 做 LRU 缓存加载函数工厂；切换 `active_release_id` 后下一请求即生效，旧请求自然完成，**不重启 `vhttpd`**。
- 云函数引擎启用 `vhttpd` 的 `execution_timeout_ms`、`promise_timeout_ms`、`memory_limit_mb`、`max_requests` 硬保护；租户仅可见自身 `wcp_env_vars`，绝不泄露宿主密钥与 `wx_app_secret`。

## 6. 模块四：Workbench 接入通用 Relay 远端目标（`desktop/`）

- 扩展 `RemoteServer`（[desktop/host/remote_servers.v](../desktop/host/remote_servers.v)）增加 `transport: "ssh" | "relay"`（默认 `"ssh"`，旧配置完全兼容）及 `relay_url` / `relay_token` 字段。
- 新增 `desktop/host/relay_target.v`：通过鉴权 WSS Relay 会话连接远端，实现协议 v1 全套操作与本地安全目录打包器（沿用 `app_bundle` 过滤规则）。
- UI 层（[desktop/remote_servers.v](../desktop/remote_servers.v) 等）在服务器添加/编辑表单提供协议切换；连接 Relay 目标后按 `capabilities` 渲染托管环境列表、部署预览/发布、版本回滚、变量管理、日志与 Takeover，并自动隐藏宿主机专属操作。

## 7. 分阶段实施路线与验收标准

- **M1（`vhttpd` 底座）**：完成多会话 Hub、动态鉴权、Relay→`http-handler` 分发、多租约 Takeover 及全套单测/集成测试，旧测试全绿。
- **M2（`examples/vxcloud/` 插件）**：完成 Schema、控制面、多租户数据面、Relay 协议 v1 服务端、邀测 Web 控制台及双租户端到端集成测试，通过 `app_bundle` 组件包校验。
- **M3（Workbench 通用 Relay 远端目标）**：完成 SSH/Relay 双协议连接、环境发现、目录打包预览/发布/回滚/变量/日志与 Takeover 联调，通过 Workbench 回归测试。
- **M4（后续规划，不阻塞邀测）**：租户虚拟运维终端（Over Relay / 可选薄 SSH Server）与公测强沙箱（DB/Storage 下沉宿主层 + SSRF 私网拦截 + S3 存储）。
