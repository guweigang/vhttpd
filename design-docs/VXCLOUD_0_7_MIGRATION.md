# 微信云 0.7.0 · 迁移兼容性基线

本轮使用两个已经运行在 vhttpd 的微信小程序，验证单应用迁入微信云托管环境的第一步。CLI 版本为 0.7.0-alpha.1，未发布。已修改本地 Meetup 代码。微信账号、线上数据和支付配置均保持不变。

开发端按 [原生接入设计](VXCLOUD_0_7_NATIVE.md) 验收。迁移扫描、服务端模拟测试和真实手机操作分开记录。

## 已验证的范围

| 项目 | 选中的应用 | 函数 | 迁移文件 | 本地探针 |
| --- | --- | ---: | ---: | --- |
| Bodytest | server/apps/bodytest | 5 | 9 | getOpenId 返回模拟用户身份 |
| Meetup | server/vhttpd/app | 6 | 43 | hello 返回模拟环境 |

两者的项目根目录都保留了无入口的 cloudfunctions。Bodytest 已清理重复安装的 Meetup，现可直接识别 server/apps/bodytest。多个候选时用 --app 指定目标。两份临时副本通过逐文件校验，探针使用独立 Worker 执行，完成后清除临时副本。真实 vhttpd 与 PollyDB 的回归使用隔离样例，未对上述两个应用执行线上调用。

### Bodytest

静态检查识别 9 处 runTransaction 和 12 个环境变量名。未命中现有静态阻断规则。需逐项核对以下事项。

- 现有小程序适配器已经处理登录、函数和存储，先在开发环境验证环境 URL 和会话切换，避免替换业务包装层。
- 支付代码引用 WX_APP_ID、WX_APP_SECRET 和支付配置。平台保存的微信登录凭据不会自动导出为这些变量。需单独确认服务端密钥注入及外部请求策略，不要放到小程序或迁移报告里。
- virtualPayNotify 的独立回调入口、签名验证及幂等处理需在开发环境另行验收。复制函数文件不会注册 HTTP 回调。

### Meetup

静态追踪补齐 36 个函数目录外的文件，包括 shared、路由依赖和许可。识别 52 处日期 API 引用。已支持顶层字符串 $url、db.serverDate() 和事务内日期。日期取函数执行节点的当前时间，序列化为 ISO 字符串，尚不支持偏移参数。客户端不得在文档内使用 $url 作为字段。

两轮适配后，静态阻断由 12 处降至 4 处，再降至 0 处。以下按原调用位置计数。扫描器对直接检测扩展并提供备用分支的条件表达式生成复核提示，仍会报告未受保护的调用。复核提示不证明备用分支可用。

| 原调用 | 位置数 | 处理结果 |
| --- | ---: | --- |
| countMeetupMates、listMeetupMates、isMeetupMate | 4 | MateService 保留原生查询。通知召唤复用同一鉴权逻辑，通用实现仅查询当前用户和双方均已接受的聚会，并检查对方资料存在 |
| listMeetupParticipation | 1 | 按当前用户、参会角色和聚会状态筛选，按创建时间倒序、文档 ID 升序分页 |
| meetupTracking | 3 | 原生存储可用时继续使用。通用实现通过事务校验成员并写入 tracking_sessions，查看位置时使用同一集合 |
| cloud.openapi | 3 | 网关支持 security.msgSecCheck、wxacode.get、subscribeMessage.send。未识别的方法仍阻断迁移 |
| cloud.getProfileAvatarURL | 1 | 服务端按项目、环境、文件所有者及头像路径签发短期链接 |

通过隔离 Relay 和内存 PollyDB 验证了 Meetup 的搭子列表、参与记录和到达上报。微信云事务支持 where、limit、skip 和 get，条件批量写入仍受限。通用查询每批最多 100 个 ID，需要在事务中读取匹配记录后计算总数和排序。大规模数据应另测耗时和事务限额。

- Meetup 已通过 UserRepository.mergeAchievements 在事务内重新读取用户文档并校验归属，按 achievement_id 去重，保留每项的第一条记录。只有新增成就或清理重复记录时才写回。该流程无需 db.command.push。
- 通用查询保留在 Meetup 的 ParticipationQueries 模块。原生查询执行失败时直接返回错误，避免切换实现绕过校验。
- Meetup 的 ContentSecurity 仅接受明确的成功响应和 pass 结论。登录提交新昵称、资料修改、昵称更新和报名评论在审核拒绝、响应缺失或调用失败时终止写入。独立部署使用已有的微信令牌服务。
- Meetup 已用 vhttpd WS Hub 实现变更通知。应用在操作成功后通过 runtime.websocketDispatch 向对应房间广播 changed，客户端再读取快照。复用现有 /realtime/ticket 鉴权与 /realtime 订阅，迁移后需确认新写入仍会触发广播。函数副本不含宿主入口，不能假定直接写库也会产生通知。无需为这条链路再实现 db.watch。

## 网关隔离与验收

- [微信 OpenAPI 和头像访问](../examples/vxcloud/README.md#微信-openapi-和头像访问)列出请求参数和文件命名约定。只允许固定微信接口。网关按项目、环境、AppID 和密钥版本隔离稳定令牌，合并并发取令牌请求。微信明确返回令牌失效时最多刷新一次，网络超时不重发订阅消息。
- Relay 继续验证短期签名授权、项目所有者、环境状态和 AppID，服务端解密环境密钥。审核使用认证身份，订阅消息检查当前环境的登录记录。调试发送记录操作审计，不记录正文和令牌。
- 隔离的真实 vhttpd、PollyDB 与模拟微信服务已覆盖三个接口、不同用户的头像访问、跨项目拒绝和删除后链接失效。真实 AppID 的接口权限、订阅模板、用户同意和小程序码扫码仍需真机验收。
- 迁移只复制函数和依赖，独立 Meetup 的宿主路由限制不会随之复制。通知函数已在 send、sendSystem、internalDispatch 路由内检查运行时提供的 context.isInternalCall，拒绝客户端直调。上线前仍须核对其他宿主路由限制及 WS Hub 分发。

## 迁移和复测

在 examples/vxcloud 执行。先安装 CLI 锁定依赖，再运行离线扫描。

```sh
npm ci --prefix cli --ignore-scripts
node cli/vxcloud.mjs inspect --root ~/WeChatProjects/miniprogram-bodytest
node cli/vxcloud.mjs migrate --root ~/WeChatProjects/miniprogram-meetup
node tests/migration.test.mjs
node tests/migration-projects.mjs ~/WeChatProjects
```

最后一条是可选的本机基准，依赖上述项目存在。测试固定两个已审查入口的内容摘要，入口变化时先重新核对。只持久化 .runtime 下的本地 JSON 报告，不把真实源码、配置值、身份和业务数据放入仓库。

## 本机验收进展

[两个独立开发环境已通过本地迁移和回退验收](VXCLOUD_0_7_DEV_ACCEPTANCE.md)。下列工作中的客户端切换、真实微信授权和支付还需在专用测试账号上完成。

## 验收顺序

1. Bodytest 先在独立开发环境验收家庭记录写入、事务回滚及跨用户权限，支付单独使用测试环境。
2. Meetup 优先验证共享仓储、路由分发和数组更新，再验证应用专用查询、微信接口和 WS Hub 订阅回归。
3. 迁移工具后续再覆盖客户端改写、数据导入及回退演练。当前只复制函数与可追踪的静态依赖，不改写客户端，不自动发布。
