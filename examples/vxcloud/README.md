---
description: vxcloud 微信小程序多租户云托管插件的站长安装手册与邀测开发者接入指南。
tags:
  - vxcloud
  - wechat-cloud
  - relay
  - workbench
title: vxcloud · 微信小程序多租户云托管插件
---
# vxcloud · 微信小程序多租户云托管插件

> [新版 VMan Auth 设计与微信云切换清单](../../design-docs/VMAN_AUTH_IDENTITY.md) 从 0.3.0 起，开发者控制台仅通过 VMan 登录。旧登录与注册接口返回 410。迁移保留原开发者 ID 和资源归属，不影响小程序用户的 `wx.login`。

`vxcloud` 是一个标准的 `vhttpd` 可安装应用插件（附带 `app.json` 与 `component.toml`），基于自研 PollyDB（通过 pgsql 协议连接） 与 `vhttpd` 通用多会话鉴权 Relay 底座，为邀测开发者提供多租户微信小程序云函数、JSONB 文档数据库、云存储、环境变量与真机 Takeover 断点联调能力。

- 详细架构与协议设计见 [vxcloud 架构设计与通用鉴权 Relay 平台方案](../../design-docs/VXCLOUD_RELAY_PLATFORM_PLAN.md)。
- 与现有单应用兼容层 [vhttpd 自托管微信云函数兼容层](../wechat-cloud-functions/README.md) 共享客户端源码，部署和运行相互独立。

## 0.8.0-rc.2 资源治理、后台任务、集合权限与版本保护

- [限额、请求追踪与告警](../../design-docs/VXCLOUD_0_8_MONITORING.md)复用现有运维页和 Workbench 日志。分钟和容量限额默认关闭。已有站点还需执行 [容量保护表迁移](migrate-capacity.sql)，详见[升级与回退演练](../../design-docs/VXCLOUD_0_8_RELEASE.md)。所有缺少 trace_json 列的旧库完成下方版本迁移后，还须在切换前一次性执行 [migrate-monitoring.sql](migrate-monitoring.sql)。新库跳过。

- 环境卡片的「后台任务」支持异步执行、延迟、固定间隔和五段 Cron，按租户轮转，自动重试默认关闭。控制台和 CLI 共享同一个持久化队列。参阅[任务语义与运维](../../design-docs/VXCLOUD_0_8_TASKS.md)和 [CLI](cli/README.md)。

- 控制台「云数据库 → 权限与索引」支持按环境、集合设置应用读写、只读或禁止访问。规则同时约束云函数和 Relay 联调。控制台管理员仍可维护数据。
- 字符串 `_id` 等值检索使用复合主键列。普通 JSON 字段仍可能扫描集合。本版不开放租户自定义 DDL。
- 发布历史支持校验清单后回滚。CLI 使用 `vxcloud rollback --env ENV_ID --release RELEASE_ID` 预检，确认后再追加 `--apply --from CURRENT_RELEASE_ID`。
- 已有 alpha.2 任务表须先备份并在副本验证[一次性调度迁移](migrate-task-scheduling.sql)。新库不要执行此 ALTER 脚本。
- 已有 0.7 库在切换应用前需执行 [0.8 增量脚本](migrate-0.8.sql) 和 [任务表脚本](migrate-tasks.sql)。新库已包含这些表和索引。详见[范围、升级与降级](../../design-docs/VXCLOUD_0_8_GOVERNANCE.md)。

## 0.7.0 应用迁移

[双项目兼容性基线](../../design-docs/VXCLOUD_0_7_MIGRATION.md) · [CLI 迁移用法](cli/README.md) · [本机双项目开发环境与回退验收](../../design-docs/VXCLOUD_0_7_DEV_ACCEPTANCE.md)

使用 `vxcloud inspect --root 项目目录` 识别 vhttpd 应用、函数依赖及接口缺口。`vxcloud migrate` 默认仅预览，指定 `--out` 才会创建独立副本。已支持函数事件的顶层字符串 $url 和无参数 serverDate()。

### 微信 OpenAPI 和头像访问

在当前环境配置微信 AppID 和 AppSecret。云函数通过 wx-server-sdk 调用以下接口，网关使用环境凭据获取稳定令牌。函数的 process.env 仅包含本环境的函数变量。微信密钥不需要写入函数代码、CLI 配置或小程序。

| 接口 | 授权及返回值 |
| --- | --- |
| `cloud.openapi.security.msgSecCheck({content, version: 2, scene, openid})` | openid 可省略，指定时须与调用者一致。业务应同时检查 errCode 为 0 和 result.suggest 为 pass |
| `cloud.openapi.wxacode.get({path, width})` | 小程序内页面路径，返回 buffer。默认宽度 430，图片上限 512 KiB |
| `cloud.openapi.subscribeMessage.send({touser, templateId, page, data, miniprogramState})` | 收件人须已在当前项目的当前环境登录。业务函数仍须校验发送权限及模板，微信拒订错误码为 43101 |
| `cloud.getProfileAvatarURL({fileID, ownerOpenid})` | 仅读取同环境下所有者匹配的头像，返回最长 600 秒的签名 URL。文件不匹配返回 null |

头像路径约定为 `avatars/<openid>_<数字>.<扩展名>`，支持 png、jpg、jpeg、gif、webp。该目录内匹配约定的文件可由其他登录用户通过业务函数访问，私密文件请存到其他路径。普通 getTempFileURL 仍只允许访问调用者自己的文件。已签发的链接可供持有者使用，文件替换、删除或过期后失效。

发布后的函数与 `debug --resources` 均可使用网关，后者也会实际调用微信，可能发送订阅消息。独立离线执行和控制台模拟身份无法调用真实微信接口。请在数据库事务外调用。跨环境迁移后，收件人应先在新环境完成微信登录。云函数加载器面向受信任的服务端代码，未提供恶意代码沙箱。

## 0.7.0 微信开发者工具真机验收

bodytest 同账号恢复和 meetup 双账号前台通知已通过[双机验收](../../design-docs/VXCLOUD_0_7_NATIVE.md)。该轮验收的插件与 CLI 版本为 0.7.0，沿用 0.6.0 SDK。

在「SDK 与联调」中核对开发环境地址，使用微信开发者工具编译和扫码预览。手机直接通过微信登录访问 vhttpd，控制台提供函数运行日志。只有需要本地接管某个账号时才连接 Workbench Relay。开发者无需提交小程序源码或上传密钥。详见 [双项目原生接入和回退](../../design-docs/VXCLOUD_0_7_NATIVE.md)。

## 0.6.0 本地开发与真机联调

[设计与验证范围](../../design-docs/VXCLOUD_0_6_DEVELOPER.md) · [小程序 SDK](sdk/README.md) · [CLI、本地运行与真机代理示例](cli/README.md)

1. 在 examples/vxcloud 执行 npm pack ./sdk ./cli。将 SDK 包安装到小程序项目，在开发机单独安装 CLI 包。当前使用本地构建，无需从 npm 获取这两个包。
2. 从环境卡片打开「SDK 与联调」，复制初始化代码。先用手机调用已发布函数，再按 requestId 从运行日志点击「联调」。
3. 在项目根目录用 `vxcloud run --function hello` 离线试跑。用 Workbench 或 `vxcloud debug --openid YOUR_OPENID` 接管该账号的全部云函数，默认 10 分钟。代码保存后下次调用生效。CLI 加 `--resources` 可使用跨 Relay 事务和最多 10 MiB 的分片上传下载，断线重连后重新发起同一文件操作可续传。会读写真实资源，请使用独立开发环境。升级时同步更新 component.toml 和 debug-entry.mts，重启后检查 /healthz/debug。
4. 使用修复版 PollyDB（PollyTree dbefff6 或含此修复的构建）可设置 VXCLOUD_DOCUMENT_PREVIEW=1，在文档列表显示前 180 个字符。老版本保持默认关闭。

## 0.5.0 数据管理

从项目的环境卡片进入「云数据库」或「云存储」。[设计与租户隔离](../../design-docs/VXCLOUD_0_5_RESOURCES.md)

- 云数据库支持集合、分页、文档增删改查及单条 JSON 导入导出。点集合名进入，点文档 ID 打开 Studio 编辑器。新增集合时一起保存第一条文档。修改会替换全文，遇到版本冲突先导出草稿再重新加载。
- 云存储支持按页浏览、上传、复制文件 ID、下载和删除。支持预览 2 MiB 以内的 PNG、JPEG、WebP 和 GIF。控制台上传属于模拟用户，同用户同路径不会覆盖。项目所有者可管理当前环境的小程序用户文件。签名下载链接有效期 120 秒，持有者可下载，请勿公开。
- 两个页面均按环境授权。文档和文件删除不能通过代码回滚撤销。原有 PollyDB 业务表无需迁移。

### 批量导入导出与字段检索

进入「云数据库」后可以直接导入新集合，也可在现有集合中操作。导入仅新增，碰到重复 ID 整批取消。JSON 使用对象数组，省略 `_id` 时自动生成。Studio CSV 使用 `_id,document` 两列，第二列是完整 JSON，保留嵌套对象和字段类型。可先导出已有集合取得模板。

```json
[
  {"_id":"sku1","meta":{"price":15},"active":true},
  {"_id":"sku2","meta":{"price":3},"active":false}
]
```

在字段路径输入 `meta.price`，选择「大于等于」，输入 `10`，可检索到 sku1。支持等于、不等于、大小比较和字段存在性。值先按 JSON 解析，普通文本可直接输入。数字字符串如 `"10"` 需要保留引号，长整型编号请用字符串。批量导出会按当前检索条件读取所有匹配页。导出期间请避免并发修改。

「云存储」支持多选本地文件，或导入一个 `.vxfiles` 包。导出的 JSON 包保存相对路径和 Base64 内容，导入后归目标环境控制台模拟用户。不同所有者的同路径文件需要先区分路径。保留原所有者和文件 ID 请使用环境备份。

- 每批最多 500 条文档或 50 个文件，整个请求不超过 4 MiB，文件按 Base64 编码后计算。写入前会显示预览。大文件可用单文件上传。
- 浏览器导出最多 10000 项、32 MiB 文档正文或 Base64 内容。超过单批导入限制的导出文件需要拆分后导入。
- 导出包含真实业务数据，请妥善保管。

### 备份与恢复

在「云数据库」或「云存储」点「备份与恢复」。每份备份包含**本环境全部文档和文件原件**，与当前集合、检索条件无关。可在未发布云函数时使用。单份上限为 500 条文档、100 个文件、合计 64 MiB。超限时整个操作失败。

1. 选择「创建手动备份」。重要变更前请先保存当前状态。
2. 在目标备份旁点「预览恢复」，核对环境、时间、缺失、冲突和相同项数量。
3. 优先选择「仅补缺失」。选择「补缺失并覆盖冲突」会替换同 ID 的不同内容。两种模式都会保留备份之后新增的条目。预览后目标数据发生变化时需重新预览。
4. 核对文档及文件内容。按需手动删除旧备份，删除不可撤销。

备份只可在原环境内恢复，不包含函数版本、配置、身份凭据、会话和日志。备份位于 `VXCLOUD_DATA_ROOT/backups/<project_id>/<env_id>/`，原件未加密，完整性校验依赖创建时的 `VXCLOUD_MASTER_KEY`。应限制目录访问，独立保管密钥，并另做异地备份。更换密钥前需保留原密钥和可恢复的副本。服务器本地备份不能抵御整机丢失。

### 自动备份与保留策略

**已有 0.5 站点升级时，先在业务库执行 [migrate-operations.sql](migrate-operations.sql)，再执行 [0.8 增量脚本](migrate-0.8.sql) 和 [任务表脚本](migrate-tasks.sql)，然后执行容量保护表迁移与一次性监控迁移。** 新库的 schema-vxcloud-pgsql.sql 已包含上述结构。迁移只增加策略表、审计表、权限表、任务表和索引，不改动现有文档和文件。下方前四份脚本可重复执行，最后一份只能执行一次。以下命令在仓库根目录运行。

```sh
psql "$DATABASE_URL" -X -v ON_ERROR_STOP=1 -f examples/vxcloud/migrate-operations.sql -f examples/vxcloud/migrate-0.8.sql -f examples/vxcloud/migrate-tasks.sql -f examples/vxcloud/migrate-capacity.sql -f examples/vxcloud/migrate-monitoring.sql
```

在环境的「备份与恢复」设置执行间隔和保留策略，保存时通过 VMan 验证。自动备份默认关闭。支持每 1、6、12、24 小时或每 7 天。首次开启或改变间隔后尽快执行一次，之后从完成时间计算下次计划。修改保留数量不会立即删除数据。点「刷新状态」查看下次计划、最近成功时间及异常代码。

- 默认最多 7 份、30 天。保留份数为 1–100，天数为 0–365，0 表示不按天数到期。超出任一条件即可清理，但至少保留最新一份。新自动备份校验成功后才清理，手动备份与无法验证清单的备份不参与。关闭计划不会删除历史备份。
- 宿主须支持 VJSX 的 app_startup 和 runtime.schedule。后台每 30 秒尝试领取一个到期环境，无需浏览器保持在线。积压时可能延迟。服务恢复后只补做一次，不逐次补齐停机期间的计划。备份失败约 15 分钟后重试，超限时先处理容量问题。多实例若使用同一数据库，须共同挂载同一个数据根目录并使用相同的平台密钥。
- 自动备份和手动备份共用单份容量限制、同机目录与密钥。此功能不替代异地容灾。定期验证恢复能力并监控磁盘空间。

### 用量与审计

环境卡片或数据页选择「用量与审计」。刷新查看文档数量及 JSON 文本字节、云文件数量与原始字节、可读备份清单的逻辑大小、当前发布包大小和函数数、历史版本数，以及滚动 24 小时的函数调用数、错误数与累计耗时。统计基于平台表和运行日志，不含数据库索引、物理文件冗余、外部流量和未记录的调用，不能直接当作账单。

审计可按控制台、Workbench 和自动任务筛选。点击操作查看执行者、对象、请求 ID、时间、结果和错误码。记录环境内的文档及文件操作、导入导出、备份与恢复、策略变更、发布回滚、控制台函数测试、变量和微信凭据修改。授权检查之前的拒绝、普通列表读取、平台登录和小程序业务请求不在此表内。未写入最终结果的记录显示「待确认」，请结合请求 ID 和资源实际状态核对。备份保留策略不会清除审计记录。

## 在线开发与 PollyDB Studio

[产品路线与 0.4.0 设计](../../design-docs/VXCLOUD_PRODUCT_ROADMAP.md) · 仅向可信开发者邀测。当前运行时未提供强沙箱。

1. 在控制台创建第一个项目，按提示创建 dev 环境。首次创建环境后自动进入云函数工作空间。已有项目可从环境卡片选择「云函数」。快速入门可以随时重新展开。
2. 发布 hello 示例，编辑 JSON 参数后测试。无需 Workbench 或真实微信凭据。模拟用户调用会执行已发布代码，可能产生写入和外部请求，建议使用独立测试项目。
3. 在左栏新建 `lib/greet.js`，填入 `module.exports = name => '你好，' + name`。切回 `index.js`，改为 `exports.main = event => require('./lib/greet')(event.name)`。检查变更清单后一起发布，再次测试。可切换树形视图，凭请求 ID 查运行日志。
4. 文件相对当前函数，支持 .js、.cjs、.json 与嵌套目录，文件名用字母、数字、下划线、短横线和点。入口 index.js 不能删除或改名。重命名后需手动调整引用。其余文件随版本保留。单次请求大小受 VXCLOUD_BODY_LIMIT_BYTES 限制，默认 256 KiB。草稿仅在当前页面，版本冲突时先复制草稿再打开最新版本合并。代码回滚不会恢复业务数据。
5. 测试历史按开发者、环境、函数隔离，保存在本标签页 sessionStorage。每组最多 15 条，超过 16384 个字符的输入和超过 32768 个字符的结果不保留完整内容。选择历史只恢复参数与结果，重新执行使用当前版本。可手动清空，退出登录时清理。不要输入密钥或敏感数据。

编辑器使用 PollyTree 的 examples/studio/sql-editor/document.mjs 和对应 npm 锁文件，一次构建 Studio JSON 组件和 CodeMirror JavaScript 编辑器。同步命令在临时目录安装锁定依赖，生成物含上游依赖许可，不要手改。以下命令在 examples/vxcloud 执行，默认 PollyTree 与 vhttpd 同级，也可设置 POLLYTREE_ROOT。

```sh
node scripts/sync-studio.mjs         # 上游更新后重新生成
node scripts/sync-studio.mjs --check
node scripts/sync-grid.mjs           # 同步 Studio 表格、CSV 组件和许可
node scripts/sync-grid.mjs --check
npm ci --prefix cli --ignore-scripts
node scripts/sync-client.mjs --check
node tests/developer.test.mjs
node tests/migration.test.mjs
node tests/migration-runtime.test.mjs
node tests/wechat.test.mjs
node tests/local-runtime.test.mjs
node tests/vxcloud.test.mjs
node tests/operations.test.mjs
POLLYD_BIN=../../../pollytree/build/pollyd bash tests/e2e-real.sh
# NODE_PATH 提供 playwright-core，CHROME 指向 Chromium
node tests/console-browser.cjs
```

端到端测试使用独立临时 Meta 和 PollyDB 内存库，身份、微信换票和微信 OpenAPI 由测试入口模拟。省略 POLLYD_BIN 可运行原 PostgreSQL 兼容性测试。浏览器回归使用模拟接口。

## 1. 运营者 / 站长安装步骤（Workbench · SSH）

1. 新库使用下方建表脚本。已完成 VMan 切换的旧库按需执行 [运维表增量迁移](migrate-operations.sql) 、[0.8 增量迁移](migrate-0.8.sql) 、[任务表脚本](migrate-tasks.sql) 、[容量迁移](migrate-capacity.sql) 和一次性 [监控迁移](migrate-monitoring.sql)。从尚未切换 VMan 的版本升级时先核验每个未关联开发者的归属，确认迁移或由管理员明确保留为不可登录的测试账号。不得按邮箱匹配。停写、备份并在副本验证后，PostgreSQL 使用 [迁移脚本](migrate-vman-only.sql)，PollyDB 使用 [一次性迁移脚本](migrate-vman-polly.sql)。两种脚本不可混跑。旧密码列仅供回滚保留，应用不再校验。保留旧账号的项目和访问令牌，切换后须重新登录控制台。
   ```sh
   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f examples/vxcloud/schema-vxcloud-pgsql.sql
   ```
2. 在宿主运行环境的 `vhttpd.toml` 一次性配置 PollyDB 的 pgsql 连接资源与多会话动态鉴权 Relay Hub（参考 `host-example.vhttpd.toml`）：
   ```toml
   [resources.db.vxcloud]
   kind = "pgsql"
   host = "${env.VXCLOUD_DB_HOST:-127.0.0.1}"
   port = 5432
   username = "${env.VXCLOUD_DB_USER}"
   password = "${env.VXCLOUD_DB_PASSWORD}"
   database = "${env.VXCLOUD_DB_NAME}"
   pool_size = 8

   [relays.workbench]
   mode = "hub"
   carrier = "websocket"
   listener = "listener:relay_edge"
   path = "/relay"
   multi_session = true
   auth_adapter = "adapter:vxcloud_relay_auth"
   auth_route = "relay/auth"
   ```
3. 在 Workbench 中选中该运行环境 → **「应用 → 安装独立应用」** → 选择 `examples/vxcloud/component.toml` → 预览并安装。
4. 在「应用变量」中填入平台环境变量：
   - `VXCLOUD_MASTER_KEY`（至少 16 字符，用于加密保存各租户的微信 `AppSecret` 与密文环境变量）
   - `VXCLOUD_DATA_ROOT`（版本包与对象存储根目录，如 `/var/lib/vxcloud`）
   - `VXCLOUD_PUBLIC_BASE_URL`（公网 HTTPS 域名，如 `https://cloud.vman.pub`）
   - `VXCLOUD_RELAY_URL`（公网 WSS Relay 地址，如 `wss://cloud.vman.pub/relay`）
   - `VMAN_CLOUD`（与 VMan Auth 一致的独立客户端密钥，换票只走回环端口 19887）
   - `VXCLOUD_ADMIN_TOKEN`（管理员生成邀请码用）
5. 通过管理员 API 生成邀测邀请码：
   ```sh
   curl -X POST https://cloud.vman.pub/api/admin/invites \
     -H "Authorization: Bearer $VXCLOUD_ADMIN_TOKEN" \
     -H "Content-Type: application/json" \
     -d '{"code":"BETA-001","maxUses":10,"note":"首批邀测"}'
   ```

## 2. 邀测开发者接入步骤（Workbench · Relay 协议）

1. 打开 `https://cloud.vman.pub/console`，登录 VMan。已关联的用户直接进入原控制台，首次开通时再输入邀请码。账号设置中可依次核验原账号和新账号并原子换绑。
2. 创建项目与环境（例如 `dev` / `prod`），填写自己小程序的 `WECHAT_APP_ID` 与 `WECHAT_APP_SECRET`（服务端加密保存），生成 Workbench Access Token（PAT）。
3. 打开通用 **vhttpd Workbench** → 添加远端目标 → 连接协议选择 **Relay（Token 鉴权）** → 填入 Relay 地址与 Token。
4. 选中目标环境 → 关联本地云函数目录（包含 `cloudfunctions/<name>/index.js`）→ 点击「预览并部署」即可秒级零停机上线，并支持版本回滚、应用变量、调用日志与真机 Takeover 联调。
5. 小程序可使用上方独立 SDK，也可沿用现有 `client/vhttpd.js`，只需设置 `baseURL: 'https://cloud.vman.pub/v1/<env_id>'`。
