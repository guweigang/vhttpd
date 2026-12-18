# Workbench 凭据组

应用仓库里的 `app.json` 声明要用哪种凭据。每个运行环境单独保存账户文件，每个安装实例单独绑定凭据 ID。同一份应用可以在测试环境绑定 `ali-test`，在生产环境绑定 `ali-prod`。

## 应用声明与使用

在已有的 `app.json` 中增加以下字段。保留原有的应用 ID、版本和入口。

```json
{
  "credentials": {
    "storage": {
      "type": "aliyun",
      "required": true,
      "description": "写入图片存储桶"
    }
  }
}
```

在 Workbench 中选择「应用 → site → 变量管理 → 凭据绑定」，查看应用需要的类型和用途。

- 有可用的账户时，选择同类型的凭据组，点「绑定所选凭据」。
- 还没有账户时，点「新建并绑定…」。在弹窗中填写凭据 ID、AK 和 SK，确认后自动绑定到 `storage`。取消或按 Esc 会丢弃本次输入，原绑定保持不变。
- 只想先保存账户时，进入「运行环境 → 环境凭据」，点「新建凭据组」。在这里也可轮换和删除已有的环境凭据。

部署预览会列出未满足的必填项，按类型筛选目标环境的凭据，也可以在弹窗里新建并选用。可选项允许部署后绑定。部署回滚会恢复本次变更的绑定，单独新建的环境凭据保留。

```ts
const account = ctx.runtime.credentials("storage");
if (!account) throw new Error("图片存储凭据不可用");
const { accessKeyId, accessKeySecret } = account;
```

每次调用按应用别名读取整组字段。未声明、未绑定、文件不可用或类型不匹配时返回 `undefined`。普通变量继续通过 `getVar` 读取。轮换时须重新填写整组字段，所有绑定该 ID 的应用将在下次调用时读到新值，已缓存的对象不会自行更新。删除前先解除应用绑定并切换关联的 ACME 引擎。

[内置模板](../src/app_meta/credential_templates.json)随运行包发布。也可在应用中定义新类型，不能覆盖内置类型。以下两个字段添加到同一份清单中，模板只描述字段，不接受默认密钥。

```json
{
  "credential_templates": {
    "image-api": {
      "name": "图片服务",
      "fields": {
        "clientId": {"label": "客户 ID", "required": true, "secret": false},
        "clientSecret": {"label": "访问密钥", "required": true, "secret": true}
      }
    }
  },
  "credentials": {"images": {"type": "image-api", "required": true}}
}
```

自定义模板随应用加载，使用该应用的凭据页或部署表单创建。只向可信应用绑定账户，应用能读取该组的全部字段。

## 文件和权限

凭据目录相对运行环境的**主配置文件**定位。同目录下的主配置共享凭据库。比如 `.runtime/credentials/ali-prod.json` 内容为

```json
{
  "type": "aliyun",
  "name": "生产图片存储",
  "values": {"accessKeyId": "YOUR_AK", "accessKeySecret": "YOUR_SK"}
}
```

- 文件名即凭据 ID，使用 1 至 64 个小写英文字母、数字、连字符或下划线，首字符为字母或数字。字段值为非空单行字符串。手工维护时用同目录临时文件原子替换。
- 文件是明文。Unix 上目录用 0700，文件用 0600，不允许符号链接。Windows 上使用系统 ACL 限制访问。运行目录应置于公开站点和版本库之外，部署包排除 `.runtime/`。列表和部署预览不回传字段值。
- 绑定与普通变量共用 `.runtime/.desktop-application-variables/<配置标识>/apps/<实例标识>.json`。配置标识取主配置文件名 SHA-256 的前 16 位，实例标识优先取安装 ID，独立应用使用应用 ID。Workbench 在 `bindings` 下写入类似 `{"storage":{"profile":"ali-prod","kind":"aliyun"}}` 的映射。不要用此片段覆盖整个变量文件。
- 别名授权限定在凭据 API。拥有任意文件读取或进程执行权限的代码仍可能直接访问同一系统用户的文件。对不互信的应用，应使用分离的操作系统账户和运行目录。

## builtin:acme

运行包提供 `builtin:acme` 模块。每个应用实例都可以单独配置、部署并在目标环境绑定账户。应用列表显示实例名，下面标出模块名。运行包升级会更新模块实现。

### 创建 HTTPS 网关

1. 在同一环境先安装业务应用，确保它有普通 HTTP 监听器和请求管线。
2. 打开「应用 → 新建应用 → HTTPS 网关」，填写实例名、端口、根域名、DNS 服务商及其区域参数。默认仅监听本机，使用 Let's Encrypt 测试 CA。对外提供服务时可勾选监听所有 IPv4 地址并切换到正式证书。
3. 添加域名路由，为每条路由选择目标应用。预览时为该实例的 `dns` 选择凭据或新建并绑定，确认后安装。
4. 后续在「应用 → 网关实例 → 变量管理」更换凭据，在「编辑路由」更新分发规则。跨环境部署时在目标环境绑定凭据。

详见 [Workbench 网关配置](../desktop/APP-INSTALLATION.md#https-网关)。

每份实例源码包含 `app.json` 和 `component.toml`。前者声明 `credentials.dns` 的类型和必填状态，后者声明引擎入口 `builtin:acme`、域名及资源参数，不写 `dns_credentials` 或密钥。安装目录的 `.runtime/` 存放 ACME 账户和证书，不打入部署包。[DNS 服务商参数表](../src/app_meta/dns_providers.json)用于生成并校验模板。HTTP-01 不需要 DNS 凭据。

### 直接写入环境配置的实例

已有 TOML 内联引擎可在「应用 → 实例名 → 变量管理」选择凭据。编辑器修改标准 `[engines.<引擎名>.options]` 配置表下的 `dns_credentials`，重启后生效。此类引擎没有独立应用包和安装记录，不能单独部署或卸载。原 ID 下轮换密钥无需改 TOML。

见[完整示例](../examples/config/acme-dns01-v2.toml)。旧配置需移除 `dns_credentials_file`，把账户字段移入新文件的 `values`，在 TOML 填入 `dns_credentials` 和 `dns_zone`。引擎通过固定别名 `dns` 读取账户。以下额外选项均用 TOML 字符串。

| 服务商 | 额外选项 |
| --- | --- |
| cloudflare、route53、volcengine | `dns_zone_id` |
| huaweicloud | `dns_zone_id`、`dns_project_id` |
| rainyun | `dns_domain_id` |
| aliesa | 复用 aliyun 凭据，填写 `dns_site_id`，可选 `dns_region` |
| vercel、ovh | 分别可选 `dns_team_id`、`dns_region` |
| namecheap | 仅确认独占区域写入时设置 `dns_exclusive_zone = "true"`，详见[区域替换风险](../vjsx-dns/README.md) |

其余服务商只需通用选项。acme-dns 的 endpoint 和 subdomain 与注册账户一起保存。
