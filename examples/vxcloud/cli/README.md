# @vman/vxcloud-cli 0.8.0-rc.2

需要 Node.js 20 及以上版本。从源码运行时先在 cli 目录执行 npm ci，然后用 node /绝对路径/cli/vxcloud.mjs 代替以下命令的 vxcloud。也可 npm pack 后在开发机安装此 tgz。

```sh
# 在含 cloudfunctions 的项目根目录执行
vxcloud inspect
export VXCLOUD_RELAY_URL='wss://cloud.vman.pub/relay'
export VXCLOUD_ENV='env_example'
# 由终端安全输入或 CI 密钥注入 VXCLOUD_TOKEN，使用控制台生成的 Workbench PAT
vxcloud envs
vxcloud deploy
vxcloud deploy --apply
vxcloud releases
vxcloud logs --function hello
```

inspect 和 deploy 接受 --root 项目目录。扫描不会执行项目代码。按语法树识别常用接口和静态依赖。每个函数需要 cloudfunctions/名称/index.js，打包 .js、.cjs、.json，忽略隐藏项和 node_modules，拒绝符号链接，最多 512 个文件、16 MiB。请检查输出路径，避免上传含密钥的配置。需要第三方包时请先打包到函数代码中。

deploy 预检即上传暂存，--apply 会重新预检并发布完整目录。存在远端删除时还需 --allow-delete。输出为逐行 JSON。--env 优先于 VXCLOUD_ENV。logs 包含 OPENID，勿放进公开日志。网络中断后先核对 releases，避免重复发布。

## 后台任务

使用控制台生成的任务专用令牌设置 VXCLOUD_TOKEN，连接目标环境的 Workbench Relay。以下示例仅使用开发环境占位符。函数须已发布。将 --key 设为每个业务操作的唯一标识，相同键与相同请求返回原任务。

```sh
vxcloud tasks --env env_dev
vxcloud tasks --env env_dev --action create --function report --data '{"period":"week"}' --key report_01 --apply
vxcloud tasks --env env_dev --action create --function cleanup --delay 300 --interval 3600 --key cleanup_01 --apply
vxcloud tasks --env env_dev --action create --function report --cron '0 9 * * 1-5' --utc-offset 480 --retries 2 --key weekday_09 --apply
vxcloud tasks --env env_dev --id tsk_example
vxcloud tasks --env env_dev --action pause --id tsk_example --revision REV --apply
```

Cron 使用五段数字表达式，与延迟和固定间隔互斥。UTC 偏移以分钟为单位，默认 480。自动重试默认关闭，最多额外 5 次，仅对幂等函数启用。

列表分页使用 --cursor 和上一页的 next。修改前读取最新 revision。resume 恢复已暂停任务，retry 只重试失败任务，cancel 停止后续执行。结果未知时先核对业务数据。首次延迟和间隔单位均为秒，固定间隔最短 60 秒。避免在命令行输入密钥，函数需要的凭据应通过环境变量管理。

## 回滚代码

需要目标环境的 rollback 权限。先核对预检输出的环境、文件数量、摘要和 previous_release_id。示例中的环境与版本均需替换。

```sh
vxcloud rollback --env env_dev --release rel_target
vxcloud rollback --env env_dev --release rel_target --apply --from rel_current
```

执行时重新校验目标文件。生效版本变化时先刷新版本列表，勿直接重试。数据库、文件、变量和权限不随代码回滚。

## 在微信开发者工具中预览

在小程序的开发配置中填入 dev 环境地址。使用微信开发者工具「预览」，扫码调用函数后通过控制台或 `vxcloud logs --env ENV_ID` 查看请求。已有 vhttpd 客户端可直接使用环境的 `/v1/ENV_ID` 基址。SDK 需要分别填写 endpoint 和 env。真机须能访问开发地址，不能直接用电脑的回环地址。旧的 preview 和 preview-source 命令已停止默认提供。

## 从已有 vhttpd 项目迁入

```sh
vxcloud inspect --root ./project
vxcloud migrate --root ./project --app server/apps/demo
vxcloud migrate --root ./project --app server/apps/demo --out ./demo-copy
vxcloud run --root ./demo-copy --function hello
```

inspect 和 migrate 在本机离线扫描，不执行应用代码。默认仅预览。--out 指定项目之外尚不存在的目录，父目录需存在。生成函数副本和 migration-report.json，并重新扫描核对每个文件。不会复制服务端启动文件、部署配置、小程序客户端或数据库。函数本身引用的 JSON 也可能含有业务配置，发布前请检查 paths 清单。

支持根目录、server、server/apps 下的应用和 server/vhttpd/app。多个候选使用 --app 显式选择。run、debug 和 deploy 也支持 --app。可将 --root 直接指向已选应用目录。只有从小程序项目根目录扫描才能看到客户端接入提示。

CLI 用 Acorn 解析 CommonJS 代码，跟踪字面量相对 require，额外收集应用目录下 shared 和 lib/dependencies 的可达模块及同名许可。报告中的 blockers 是需适配位置数，review 表示需要人工核对。客户端提示按文本匹配。动态模块、变量别名、定制运行时、HTTP 回调和外部服务仍需单独验收。不会自动重写项目，也不会因静态检查通过而自动部署。

## 直接运行本地云函数

使用和部署相同的目录结构。在项目根目录新建 cloudfunctions/hello/index.js，写入以下内容。

```js
const cloud = require('wx-server-sdk')
cloud.init({env: cloud.DYNAMIC_CURRENT_ENV})
exports.main = async event => {
  const {OPENID, ENV} = cloud.getWXContext()
  if (!event.read) return {source: 'local', env: ENV, greeting: event.greeting}
  const db = cloud.database()
  return db.collection('todos').where({owner: OPENID}).limit(10).get()
}
```

```sh
vxcloud run --function hello --data '{"greeting":"你好"}'
```

run 无需登录或联网，默认用 local 作为模拟身份和环境，可传 --openid、--env 和 --root。程序本身发出的网络请求不受此命令限制。run 不连接云资源。CLI 的 JSON 结果写入标准输出，函数日志和错误写入标准错误。内置 wx-server-sdk 兼容层支持本地模块、JSON 和嵌套 callFunction。第三方依赖需事先打包。函数只应来自可信项目，Worker 不提供安全沙箱，也不会自动注入开发机环境变量或线上密钥。

## 真机直接联调与热更新

1. 在控制台「SDK 与联调」复制 Relay 和环境配置，通过 VXCLOUD_TOKEN 提供 PAT。用测试手机调用已发布的函数，按 requestId 在运行日志找到对应账号，点击「联调」。
2. 在项目根目录选择一条命令。第一条禁用云资源，第二条允许操作当前环境的真实数据。一次只运行一个接管会话。

```sh
vxcloud debug --openid YOUR_OPENID --ttl 600
vxcloud debug --openid YOUR_OPENID --ttl 600 --resources
```

3. 看到 active 为 true 后，再用手机调用 hello。传入 greeting 字符串可测试本地逻辑。开启代理后传入 read 为 true 可查询 todos。修改函数或依赖并保存，再次调用即可看到新结果和终端中的 revision。无需启动 HTTP 服务、重连或部署。
4. 同一调用和它的子函数使用同一份本地副本。文件保存出错只影响使用该副本的请求。当前账号在该环境的全部函数都被接管，缺失的函数直接报错，其他账号继续调用云端。Ctrl+C、到期或断线后新请求恢复云端。

**--resources 会产生真实读写，停止联调不会撤销写入。** 建议使用独立开发环境。数据库按项目和环境隔离，业务数据归属条件需由云函数设置。存储按已登录微信用户检查所有权。函数收到的身份来自云端，event 中自填的 OPENID 不生效。写入记录可在「用量与审计」查看。超时后先核对结果，避免重复写入。

| 能力 | 本地直接联调范围 |
| --- | --- |
| 数据库 | collection、doc、where、orderBy、skip、limit、get、count、add、set、update、remove 和已支持的 db.command。支持跨 Relay 的 runTransaction |
| 云存储 | uploadFile、downloadFile、deleteFile、getTempFileURL。单文件上限为 10 MiB 和服务端配置中的较小值，支持分片续传 |
| 运行限制 | 普通本地执行约 3.5 秒，开启资源代理后本地执行最多 25 秒，事件 256 KiB，结果 1 MiB。服务端还会应用自身限制 |
| 服务升级 | 更新应用和 component.toml 并重启，确认 /healthz/debug 返回 vxcloud-debug。打包 CLI 时保留 npm prepack 步骤以带上同版云函数运行时 |

## 跨 Relay 事务

更新 CLI 与微信云服务端后执行 `vxcloud debug --openid YOUR_OPENID --resources`。本地函数沿用回调式 API，回调返回才提交，抛错则回滚。以下示例要求当前用户已有对应的计数文档。

```js
const db = cloud.database()
const {OPENID} = cloud.getWXContext()
return db.runTransaction(async tx => {
  const ref = tx.collection('counters').doc(OPENID)
  const {data} = await ref.get()
  if (data.value >= 100) throw Error('达到上限')
  await ref.update({data: {value: db.command.inc(1)}})
  return (await ref.get()).data.value
})
```

- 在回调里只使用 tx 访问数据库。支持按文档 ID 读写及集合 add，遵循云端 SDK 事务限制。禁止嵌套事务、集合扫描、存储操作和嵌套调用云函数。请先准备业务数据，再进入事务。
- 一个事务最长 5 秒，当前专用资源引擎最多并发两笔。提交前断线的事务由 dbx 到期回滚，不能换连接接续。提交时断线或收到 TRANSACTION_COMMIT_UNKNOWN 时，先核对业务数据及「用量与审计」里的 transaction.commit，再决定是否重试。客户端不会自动重放业务写入。

## 分片传输和断点续传

继续调用 cloud.uploadFile 和 cloud.downloadFile。大于 384 KiB 的文件自动分片。CLI 终端显示请求 ID、方向和已完成片数，例如 `downloadFile 3/8`。所有分片和完整文件均校验 SHA-256。

1. 传输中断后，使用同一环境和微信账号重新接管。若会话仍在线，可直接再次调用文件操作。
2. 上传使用相同的 cloudPath 和相同文件内容。下载要在同一开发机和用户目录下使用相同的 Relay 地址及 fileID。已验证的分片会跳过，损坏的分片会重新传输。下载期间内容改变会返回 FILE_CHANGED，再次调用将按新内容下载。
3. 将可重试的文件操作和扣款、计数等其他副作用分开。断点只保留文件字节，不会恢复 JS 执行栈。若最后一次上传提交结果未知，先核对云端文件。

上传暂存位于服务端 VXCLOUD_DATA_ROOT/relay-parts/环境ID，下载暂存位于开发机 ~/.vxcloud/downloads。暂存为明文，请保护目录。成功后清理，超过 24 小时未更新的目录在后续访问时清理。每环境的上传目录和本机下载目录各允许 16 个未完成传输。SDK 返回完整 Buffer，处理时仍需容纳完整文件。此能力作用于 CLI 直接联调，不改变小程序直连或 --port 模式。

## 转发到已有 HTTP 服务

1. 用手机调用已发布函数，按 requestId 在运行日志中确认测试账号，点击「联调」。未接管的账号继续使用当前云端版本。
2. 启动自己的本地服务。以下示例存成 local.cjs，用 node local.cjs 运行，验证手机能看到 local 和请求 ID。

```js
require('node:http').createServer(async (req, res) => {
  const chunks = []
  for await (const chunk of req) chunks.push(chunk)
  const event = JSON.parse(Buffer.concat(chunks).toString())
  res.setHeader('content-type', 'application/json')
  res.end(JSON.stringify({result: {from: 'local', path: req.url, keys: Object.keys(event)}}))
}).listen(8787, '127.0.0.1')
```

3. 另开终端执行 vxcloud debug --openid YOUR_OPENID --port 8787 --ttl 600，看到 active 为 true 后再用手机调用。可用 node --inspect local.cjs 观察本地处理。调试期间该环境该账号的所有云函数都走本机，登录与存储仍在云端。
4. Ctrl+C 结束，TTL 可设 1 至 900 秒。断开后新请求恢复云端，需要重新执行命令才能再次接管。进行中的请求可能已经写入，失败时不会切换云端重试。

在 --port 模式下，CLI 仅向 127.0.0.1 转发 POST /functions/名称、事件 JSON 和 x-vxcloud-request-id。不会转发 Authorization，不提供本地微信身份或数据库代理。服务需在 4 秒内返回 JSON，成功响应包含 result，响应上限 2 MiB。CLI 回传对应请求 ID。需要 vjsx 本地运行环境时可继续用 Workbench 的接管流程。

## 追踪与告警

使用包含 logs 权限的 Workbench 令牌。服务端需要 0.8.0-rc.2 或更新版。

```sh
vxcloud logs --env "$VXCLOUD_ENV" --health
vxcloud logs --env "$VXCLOUD_ENV" --request "$REQUEST_ID"
```

从小程序响应或任务执行记录取得顶层请求 ID。查询结果包含原有的 OPENID，请避免将原始日志转发到公共渠道。

持续接收当前环境告警和恢复通知可运行 `vxcloud logs --env "$VXCLOUD_ENV" --health --watch`。首次报告已有异常，随后每 30 秒检查，按类型与级别去重，输出单行 JSON。进程退出或 Relay 断开后停止。可用 `VXCLOUD_TRANSFER_TIMING=1` 记录本地资源代理各分片往返时间。
