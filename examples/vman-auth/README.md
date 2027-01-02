# VMan Auth

[统一身份、跨设备登录与微信云迁移设计](../../design-docs/VMAN_AUTH_IDENTITY.md) 定义新版账号体系。0.2.0 需要同时升级支持 identity_pair_*、identity_devices 和 passkey_recover_* 的运行包。

[Workbench 组件入口](component/component.toml) 和 [应用清单](component/app.json) 位于 component 目录。组件包含打包后的 VJSX 模块和登录页。运行需要支持 managed_vault、passkeys、managed_federation 的 vhttpd，服务端不需要 Node.js。宿主服务参考 [systemd 示例](deploy/vhttpd-vmanauth.service) 和 [Gateway 路由](deploy/gateway.add)。

## 用户流程

1. 在 auth.vman.pub 创建 VMan 通行密钥，或选择已启用的 Google、GitHub 登录。可在已登录时主动绑定另一个提供商。第三方身份按提供商和稳定用户 ID 区分，不按邮箱合并。
2. AgentMail 已有工作区可以用恢复密钥登录后绑定。微信云需在停用旧密码登录前核对所有开发者归属，已关联的账号直接使用 VMan。首次开通新产品账号需要该产品的邀请码。
3. 下次点击「使用 VMan 登录」。两个产品分别颁发原有的本地会话。产品退出只清除相应产品的登录状态。共用设备还需在 auth.vman.pub 退出 VMan。
4. 原有的工作区通行密钥留在 mail.vman.pub，VMan 通行密钥只在 auth.vman.pub 使用。工作区密钥、MCP 授权、小程序 wx.login 与 Workbench 管理凭据都保持独立。

## 敏感操作与五分钟验证

VMan Auth 0.3.0、AgentMail 0.13.0 和微信云 0.4.0 需先部署包含 `identity_verify`、`passkey_verify_begin` 和 `passkey_verify_finish` 的运行包，再依次更新认证站和产品。发布时保留安装 ID、应用密钥和工作区目录。已打开的旧页面需刷新后才能显示新弹窗。

| 页面 | 需要近期身份验证的操作 |
| --- | --- |
| VMan 账号中心 | 设置用户名、添加或删除通行密钥、绑定第三方账号、生成恢复码、退出其他设备、产品绑定和换绑 |
| 已绑定 VMan 的托管 AgentMail | 邮箱或助理地址修改、令牌签发和轮换及撤销、工作区通行密钥增删、解除绑定 |
| 已配置 VMan 的微信云 | 创建环境、修改微信凭据、签发或撤销 Workbench 令牌、验证换绑双方 |

昵称可独立修改，无需先设用户名。查看设备、日常登录和读取任务不触发验证。单机版和没有绑定 VMan 的旧工作区仍使用原有本地身份路径。扫码登录没有初始敏感权限。

- vhttpd 在当前会话内写入验证截止时间，最长 300 秒，受原会话到期时间限制。普通读取、重试和票据兑换均不续期。扫码来源标记保留。通行密钥验证使用独立的、绑定当前会话的挑战。第三方回调按已有身份映射验证，错误账号不会自动绑定。第三方可复用已有登录态，不保证每次都要求重新输入密码。
- VJSX 的 `sdk/vjsx/auth.mjs` 通过 `auth.session.requireRecent()` 检查当前会话。两款产品内嵌 `sdk/vjsx/step-up-browser.js`，更新共享脚本后同步两个页面并运行 UI 测试。服务端先返回 403，浏览器尝试静默获取一次性授权码，无法取得时用弹窗引导验证，再提交原请求一次。产品表单留在原窗口内。取消、网络异常和账号不符时不自动重试。
- 产品使用专用 stepup 授权码，按产品、用途和 PKCE 校验，最长有效 60 秒且不超过验证截止时间。兑换在服务端进行，产品校验当前账号绑定后才允许写入。授权码和 verifier 不得记入日志。保留认证站单写入通道，避免并发兑换。

## 部署和恢复

- 单实例单 VJSX lane。只在回环地址监听 19887。网关仅转发 /、/api 及下列两条回调路径，不能转发 /internal/exchange。两个产品在同一主机上通过回环 HTTP 兑换短期单次授权码。兑换绑定了产品、操作、客户端密钥和 SHA-256 验证值。浏览器只在指定来源及原弹窗间传递授权码。VMan Cookie 限当前主机，产品不读取它。
- 在受保护的实例目录中保留 .runtime。VHTTPD_WORKSPACE_DIR/master.key 为 32 随机字节的十六进制编码。VMAN_ROOT、VMAN_MAIL、VMAN_CLOUD 分别使用独立的 32 字节随机密钥，均编码为 64 个小写十六进制字符。每款产品只取对应的客户端密钥。VMAN_PENDING 指向可写私有目录。各目录权限 700，密钥文件 600。清理临时记录时仅清理超过 15 分钟的 pending 文件。
- Google Web 应用的回调为 https://auth.vman.pub/api/auth/callback/google ，GitHub OAuth App 的回调为 https://auth.vman.pub/api/auth/callback/github 。通过受保护的服务环境文件注入 GOOGLE_CLIENT_ID、GOOGLE_CLIENT_SECRET、GITHUB_CLIENT_ID、GITHUB_CLIENT_SECRET。缺少任一提供商配置时隐藏该入口。更新配置后重启身份服务。Google 只申请 openid 和 profile，GitHub 只申请 read:user。上游访问令牌仅用于当次读取用户标识。
- 备份时保护各安装目录、.runtime 下的身份状态、凭据、密钥及两个产品各自数据库。恢复时保留安装路径、安装 ID、主密钥和 VMAN_ROOT。丢失这些状态可能导致原账号无法再通过 VMan 登录。启用前先在独立环境验证恢复。临时授权码不应随备份还原。
- 电脑展示三分钟有效的登录码，手机核对八位数字后确认。领取凭据只在发起端内存中持有。扫码会话不能继续批准配对或直接修改敏感凭据。敏感操作可以在当前页面重新验证，无需退出。
- 用户名和昵称保存在 VHTTPD_WORKSPACE_DIR/profiles，按单写入线程部署并纳入私有备份。恢复码离线保存，恢复时注册新通行密钥，轮换恢复码并停用原有第三方登录，重新绑定后恢复使用。设备撤销针对认证域，已签发的产品会话仍须单独退出。
- 微信云开发者只有一个 VMan 入口。换绑需要分别核验原账号和目标账号，微信云事务内更新映射并轮换控制台会话。AgentMail 的原工作区密钥与独立 Agent Token 保留。

## 构建和验证

在本目录安装 package.json 指定的依赖，或让 NODE_PATH 指向同版本的 node_modules 目录。构建前确保 VJSX 包含 Fetch 的独立 Set-Cookie 和 URL 编码表单解析支持。

```sh
sh build.sh
VJSX_BIN=/path/to/vjsx sh tests/production.sh
VJSX_BIN=/path/to/vjsx sh tests/run.sh
VJSX_BIN=/path/to/vjsx sh tests/products.sh
CHROME_BIN=/path/to/chromium VHTTPD_BIN=/path/to/vhttpd bash tests/device.sh
```

server.mjs 为实际 HTTP 实现，使用 Better Auth 1.7.1 的 Google 和 GitHub 模块，结合 vhttpd 原生会话与 Passkey。production.sh 用模拟上游响应验证实际处理器。auth.mjs 和 tests/social.mjs 保留完整 Better Auth OAuth Provider 的兼容性测试，使用内存数据库，测试中的客户端和自动同意配置不用于生产。产品换票是当前两个第一方应用间的专用协议，不提供通用 OIDC 发行服务。

## 0.4.0 升级

先更新 vhttpd，确认运行时提供 [Auth Host API](../../design-docs/AUTH_HOST_API.md)，再原位更新组件。保持安装 ID、域名、工作区目录、主密钥与 VMAN_ROOT 不变。不要重新初始化身份库。原有 Cookie、外部账号映射、公钥及计数器继续使用。旧运行时不能直接运行 0.4.0。

服务端使用 [Auth SDK](../../sdk/vjsx/auth.mjs)，浏览器使用 [WebAuthn 模块](../../sdk/vjsx/auth-browser.mjs)。修改浏览器模块后执行 sh build.sh，同步内嵌脚本和服务端包。产品授权、协议同意、外部身份校验及最后一枚凭据的删除限制由本应用负责。
