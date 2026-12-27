# VMan Auth

[Workbench 组件入口](component/component.toml) 和 [应用清单](component/app.json) 位于 component 目录。组件包含打包后的 VJSX 模块和登录页。运行需要支持 managed_vault、passkeys、managed_federation 的 vhttpd，服务端不需要 Node.js。宿主服务参考 [systemd 示例](deploy/vhttpd-vmanauth.service) 和 [Gateway 路由](deploy/gateway.add)。

## 用户流程

1. 在 auth.vman.pub 创建 VMan 通行密钥，或选择已启用的 Google、GitHub 登录。可在已登录时主动绑定另一个提供商。第三方身份按提供商和稳定用户 ID 区分，不按邮箱合并。
2. 已有用户先按原方式登录产品。AgentMail 在「我的邮箱 → 登录与恢复」点击「绑定 VMan 账号」。微信云在开发者控制台账号栏点击「绑定 VMan」。弹窗中核对 VMan 账号和产品后确认。第一次开通产品依旧需要该产品的邀请码。
3. 下次点击「使用 VMan 登录」。两个产品分别颁发原有的本地会话。产品退出只清除相应产品的登录状态。共用设备还需在 auth.vman.pub 退出 VMan。
4. 原有的工作区通行密钥留在 mail.vman.pub，VMan 通行密钥只在 auth.vman.pub 使用。工作区密钥、MCP 授权、微信云开发者密码、小程序 wx.login 与 Workbench 管理凭据都保持独立。

## 部署和恢复

- 单实例单 VJSX lane。只在回环地址监听 19887。网关仅转发 /、/api 及下列两条回调路径，不能转发 /internal/exchange。两个产品在同一主机上通过回环 HTTP 兑换短期单次授权码。兑换绑定了产品、操作、客户端密钥和 SHA-256 验证值。浏览器只在指定来源及原弹窗间传递授权码。VMan Cookie 限当前主机，产品不读取它。
- 在受保护的实例目录中保留 .runtime。VHTTPD_WORKSPACE_DIR/master.key 为 32 随机字节的十六进制编码。VMAN_ROOT、VMAN_MAIL、VMAN_CLOUD 分别使用独立的 32 字节随机密钥，均编码为 64 个小写十六进制字符。每款产品只取对应的客户端密钥。VMAN_PENDING 指向可写私有目录。各目录权限 700，密钥文件 600。清理临时记录时仅清理超过 15 分钟的 pending 文件。
- Google Web 应用的回调为 https://auth.vman.pub/api/auth/callback/google ，GitHub OAuth App 的回调为 https://auth.vman.pub/api/auth/callback/github 。通过受保护的服务环境文件注入 GOOGLE_CLIENT_ID、GOOGLE_CLIENT_SECRET、GITHUB_CLIENT_ID、GITHUB_CLIENT_SECRET。缺少任一提供商配置时隐藏该入口。更新配置后重启身份服务。Google 只申请 openid 和 profile，GitHub 只申请 read:user。上游访问令牌仅用于当次读取用户标识。
- 备份时保护各安装目录、.runtime 下的身份状态、凭据、密钥及两个产品各自数据库。恢复时保留安装路径、安装 ID、主密钥和 VMAN_ROOT。丢失这些状态可能导致原账号无法再通过 VMan 登录。启用前先在独立环境验证恢复。临时授权码不应随备份还原。
- 微信云首次成功换票后会创建 wcp_vman_links，已绑定身份不能直接改绑到其他开发者。AgentMail 在加密工作区存储中维护身份索引。撤销绑定及迁移账号暂未提供自助入口。

## 构建和验证

在本目录安装 package.json 指定的依赖，或让 NODE_PATH 指向同版本的 node_modules 目录。构建前确保 VJSX 包含 Fetch 的独立 Set-Cookie 和 URL 编码表单解析支持。

```sh
sh build.sh
VJSX_BIN=/path/to/vjsx sh tests/production.sh
VJSX_BIN=/path/to/vjsx sh tests/run.sh
```

server.mjs 为实际 HTTP 实现，使用 Better Auth 1.7.1 的 Google 和 GitHub 模块，结合 vhttpd 原生会话与 Passkey。production.sh 用模拟上游响应验证实际处理器。auth.mjs 和 tests/social.mjs 保留完整 Better Auth OAuth Provider 的兼容性测试，使用内存数据库，测试中的客户端和自动同意配置不用于生产。产品换票是当前两个第一方应用间的专用协议，不提供通用 OIDC 发行服务。
