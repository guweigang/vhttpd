# 微信云 0.6.0 · 本地开发与真机联调

本轮从控制台环境卡片进入「SDK 与联调」，复制实际服务地址和环境 ID。开发者先用手机调用一个已发布的函数，按请求 ID 在运行日志定位测试账号，再选择 Workbench 或 CLI 开启限时接管。更换联调工具无需修改小程序请求域名。

## 复用边界

| 入口 | 现有能力 | 0.6.0 接入方式 |
| --- | --- | --- |
| [小程序 SDK](../examples/vxcloud/sdk/README.md) | wechat-cloud-functions 的客户端、微信登录和存储接口 | 独立 CommonJS 包与类型声明，init 绑定环境，按服务地址和环境缓存会话 |
| [CLI](../examples/vxcloud/cli/README.md) | Workbench Remote v1 和 PAT | envs.list、deploy.prepare、deploy.commit、logs.query、releases.list |
| 真机 | vhttpd debug/control 和 debug/http | 远端认证后按环境、OPENID、Relay 连接匹配，CLI 运行本地函数，或按 --port 转到回环端口 |
| 控制台 | 环境列表与函数日志 | 生成接入片段，只允许真实账号格式进入联调引导，排除 console 模拟身份 |
| 数据库 | PollyDB Studio 表格和 PollyDB 字符串切片 | 可选文档摘要，复用既有授权、字段过滤和游标 |

SDK 包只带客户端代码。共享实现修改后同步到小程序示例并运行 scripts/sync-client.mjs。旧入口沿用显式登录。新入口在缺失或过期时合并同实例的并发登录。HTTP 401 仅清除此次所用会话，失败不重放写请求。微信凭据在服务端，管理令牌仅用于开发工具。

CLI 读取本地目录，inspect 输出文件、大小、函数和可疑调用位置。扫描是启发式检查，尚未自动重写源码。deploy 复用服务端文件差异，默认暂存，发布和跨版本删除均需要显式参数。发布沿用 relay 渠道审计。完整目录发布前要同步控制台修改，预检与提交之间仍应避免多人并发发布。

## 本地执行和云资源代理

- run 离线执行一次。debug 默认直接运行本地 cloudfunctions，显式 --port 保留原 HTTP 转发。每次调用按部署文件规则复制到独立临时目录，由 Node Worker 加载。CLI 打包时复用 lib/cloud 的加载器、调用上下文和 SDK 兼容实现，源码运行直接引用同一份实现。Worker 默认空环境，不需要 PAT、数据库口令或小程序会话凭证。
- 热更新以请求为边界。每次读取项目并计算内容摘要，代码变更不重建 Relay 租约。单次调用及其嵌套函数共享该次副本，结束后销毁 Worker 和文件。复制期间多文件保存没有原子性保证。仅运行可信代码，Worker 用于隔离状态和限制运行时间。
- 服务器在微信认证后生成有效期 30 秒的签名凭证，包含项目、环境、微信身份和请求 ID，由 vhttpd 随 debug/http 递交给命中的接管连接。CLI 的 --resources 开关控制是否向本地函数开放代理，服务端始终校验 Relay takeover 权限、凭证、有效期、环境归属和状态。凭证仅限短期内使用，支持一次调用内多次资源请求。
- workbench/remote/debug.resource 仅接受 SDK 级别的操作。数据库链式语句和 command 经白名单转换后在服务端调用原有 SDK，复用分区绑定和字段校验，不提供原始 SQL。存储继续校验 OPENID 和逻辑路径，二进制通过 Base64 传输。写操作通过 relay 渠道记录 debug.write 和原始请求 ID。数据库事务绑定原始连接。
- 手机请求等待本地返回期间占用 vjsx 线程。资源代理独立使用 vxcloud_debug 引擎，/healthz/debug 为该引擎绑定 HTTP 监听器，使多监听器模式下 Relay 能正确找到执行引擎。专用入口不启动备份调度器。
- 新增验证覆盖双请求并发、嵌套函数快照、修改依赖和语法错误恢复、数据库条件更新、二进制存储往返、跨环境和跨租户拒绝、无效凭证、写入审计及独立 npm 包运行。

## 跨 Relay 事务与分片传输

服务端通过 Workbench capabilities 声明 debug.transaction 和 debug.transfer。CLI 在开启资源代理前检查两项能力。两类操作沿用 debug.resource、PAT 权限、短期凭证和环境归属校验，无需新端口或数据库表。

- 事务回调在本机执行，begin、step、commit、rollback 通过同一 Relay 连接发送。资源引擎使用 vhttpd dbx 的会话、串行化隔离和超时回收，仅向客户端返回随机引用。服务端绑定连接、开发者、项目、环境、OPENID 和原请求 ID，校验递增序号。事务步骤只调用 createDatabase 的白名单方法。服务器上的 vxcloud_debug 保持单线程，使会话映射和 dbx 连接归属稳定。
- 回调成功后等待已提交的操作完成，业务数据和 transaction.commit 审计在同一事务写入。回调失败主动回滚，连接丢失由 dbx 在 5 秒期限后回收。提交结果未知时不重试。单个资源引擎同时最多 2 笔，避免耗尽共享连接池。
- 传输切成 384 KiB 的二进制分片，经 Base64 封装在每次 1 MiB 的 RPC 预算内。清单包含长度、整体和各片 SHA-256。上传利用 status、part、finish，校验后才调用原存储服务发布。下载通过 download 和 read 获取清单与分片，每次检查文件所有者和内容版本。资源线程最多缓存一个已验证文件。客户端和服务器都在重新发起时扫描并校验已有分片。
- 上传暂存绑定项目、环境、OPENID、路径和清单，下载暂存绑定 Relay、环境、OPENID、带命名空间的文件 ID 和清单。暂存目录 24 小时后惰性清理，各限 16 项。当前上限 10 MiB，仍使用整文件 Buffer，详细限制和重试方式见 [CLI 指南](../examples/vxcloud/cli/README.md)。
- 回归覆盖事务内读取本次更新、主动回滚、提交前断线、成功审计、10 MiB 文件双向 27 片、上传下载分别断开后新连接跳过首片、损坏片替换与过期清理。

## 失败语义

- 连接由 vhttpd 校验 PAT、作用域和环境归属。CLI 先检查本地端口，只申请单账号、最长 900 秒的租约。租约不自动续期。
- --port 模式的本机服务接收事件和关联 ID。CLI 不向本机服务传递手机会话凭证，不跟随 HTTP 重定向。此模式适合验证请求、响应和本地业务逻辑，不模拟云端数据库或 wx-server-sdk 身份。
- 本机失败或超时，已接管的请求返回失败。执行结果未知时由调用方核对业务状态。Ctrl+C、租约到期或连接失效后新请求走当前发布版本，重新接管需显式启动。
- 真实服务验证使用临时数据库、真实 vhttpd / vjsx / Relay、模拟微信换票和 wx 客户端。覆盖两个账号、强制断连、主动停止、到期、发布及回滚。实体手机、微信合法域名和实际公网代理需在部署目标另行验收。

## PollyDB 兼容

PollyTree dbefff6 已修复文本截取边界并增加 LEFT。已验证修复版 pgwire 下 LEFT(body::text, 180) 可以预览短 JSONB。站长确认版本后设置 VXCLOUD_DOCUMENT_PREVIEW=1 并重启。默认关闭以兼容旧版，不用危险的超长 SUBSTRING 做能力探测。仅文档列表启用摘要，导出和恢复仍读取全文。此轮无需新增业务表。
