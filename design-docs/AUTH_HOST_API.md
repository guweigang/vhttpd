# vhttpd Auth Host API 与 VJSX Auth SDK

一个应用可以自己作为身份签发方。它只需要安装实例、持久化的托管状态和自己的 HTTPS 域名，无需配置 VMan、OAuth 或产品数据库。独立应用拥有独立账号，不能借此读取其他应用的凭据。需要跨产品身份时才使用 VMan Auth。

## 边界

浏览器通过 WebAuthn 创建凭据或签名。应用检查请求来源、协议同意、允许的操作及产品策略。SDK 负责凭据编解码、会话 Cookie、扫码和近期验证。vhttpd 绑定安装实例，校验权限、挑战、签名和会话，在原有存储上原子更新状态。第三方身份的 proof 必须来自服务端可信换票结果。禁止把整个 Host API 映射到 HTTP，禁止把请求体直接解包成 Host 参数。

## 服务端契约

在 VJSX 服务端使用 globalThis.vhttpdHost.auth。每个方法接收一个普通对象，字段值为字符串，无参时可省略对象。token 是原始会话值，由 Host 构造 Bearer。返回 JS 对象或数组，失败抛出带稳定错误码的 Error。只暴露下表的固定方法，不提供任意操作分发。

| 命名空间 | 方法 | 输入和结果 |
| --- | --- | --- |
| identity | create, login, bind, verify, recovery | 新建或凭 proof 登录返回 token。绑定和验证需要 token 与 proof。生成恢复码需要 token |
| passkey | beginRegistration, finishRegistration, beginAuthentication, finishAuthentication, beginVerification, finishVerification, beginRecovery, finishRecovery, list, remove | origin 取自服务端配置。注册和复验绑定 token，恢复绑定 recovery。开始返回 challenge、rp、handle，完成提交 id、client、data、handle，断言还需 signature。登录返回 token，复验只刷新原会话 |
| session | current, list, revoke, logout, requireRecent | token 指定当前会话。撤销接受设备 id 或 others。近期验证只检查当前会话，失效抛出 reauth_required |
| device | create, status, approve, reject, cancel, claim | 创建提交 audience 和 challenge。决策绑定 token 和 expected 账号。只有持有 verifier 的发起端可以领取或取消 |

Host 保留原有能力开关。使用 WITH_VAULT=1、WITH_PASSKEYS=1 构建，配置持久化主密钥，组件声明 mcp_managed_access、managed_workspaces、managed_federation、managed_identity_issuer、managed_passkeys 为 true 及 managed_public_host。VJSX 的便捷层只向浏览器发送公开结果，凭据及会话不写日志。

## 状态与交互

* 首次注册先创建待确认身份，临时 Cookie 只供完成注册使用。挑战在 120 秒内一次有效。已有账号添加凭据要求近期验证。登录与二次验证使用不同挑战，后者必须对应当前账号。
* 扫码发起端保存随机 verifier，二维码只包含 challenge。手机确认目标及配对码后，原浏览器凭 verifier 在 180 秒内领取一次。配对会话不能直接用于近期验证。
* 登录会话最长八小时，近期验证窗口为五分钟且不超过会话到期时间。恢复成功会替换旧凭据、失效旧会话并轮换恢复码。VMan 保留其账号资料、同意流程、产品授权码、Cookie 名和对外 HTTP 协议。

## 迁移与验收

先升级运行时，再升级应用。保持组件 ID、安装 ID、存储路径、主密钥、外部身份 proof 密钥及域名不变。沿用 managed、identities、challenges 等原有记录，不复制或重写凭据。旧 managedAccess 继续服务旧应用，可回滚应用包。换域名或重装实例不属于此次迁移。

验收包括原入口写入的凭据经新入口登录、独立应用注册登录、错误会话与重放拒绝、VMan 浏览器扫码和恢复、产品 SSO。测试只使用临时安装和虚拟认证器。

## SDK 接入

[独立示例](../examples/auth-passkey/README.md) 展示从打包到虚拟认证器回归的流程。SDK 按请求读取 Cookie。createAuth 的参数来自服务端固定配置。下面的片段位于已经校验 Origin、方法及 JSON 类型的路由内。

```js
import {createAuth} from '../../sdk/vjsx/auth.mjs'
const auth = createAuth({origin:'https://identity.example.test',cookie:'auth'})

function login(ctx, input) {
  const {passkey} = auth(ctx)
  return input
    ? passkey.finishAuthentication(input)
    : passkey.beginAuthentication()
}
```

浏览器将开始接口的结果传给 passkeyCredential(options)，把返回对象提交到完成接口。注册或恢复时使用 passkeyCredential(options, {register:true})。浏览器端模块只负责 WebAuthn，应用自行提供网络请求、交互与取消逻辑。

SDK 的 session.current() 返回当前账号 ID 或空字符串，requireRecent() 返回截止时间（Unix 秒）。登录、恢复、扫码领取会自动设置 __Host- 前缀的 Secure、HttpOnly、SameSite=Lax Cookie。下一次请求才会读到该 Cookie。设备列表沿用原存储返回的字符串布尔值，判断时必须显式比较 'true'。签发授权码时不要超出近期验证的剩余时间。

设备扫码用 device.create(audience, challenge => origin + '/#pair=' + challenge) 创建。只展示返回的 matrix、pin 和目标产品。verifier 留在发起端内存，禁止放进二维码或日志。手机端确认账号和配对码后调用 device.decide(expected, challenge, true)。发起端用 device.claim(verifier) 领取。产品需限制 audience 和回调来源。

原生 Host 仅供可信服务端代码使用。它提供底层凭据操作，不能代替业务路由权限检查。SDK 在已有账号增加或删除通行密钥、绑定身份、生成恢复码及撤销会话前检查近期验证。产品还应决定是否允许删除最后的登录方式。
