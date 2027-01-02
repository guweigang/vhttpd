# 独立 Passkey 登录示例

这是一个单独的 Workbench 组件，使用自己的身份存储和 HTTPS 域名。运行时无须 VMan、OAuth 提供商或 SQL 数据库。此示例开放注册，供隔离环境演示。对外发布前按产品需求增加注册限制、恢复入口和隐私条款。

## 构建

在仓库根目录执行以下命令。需要 vhttpd 的常规构建依赖、libfido2 及 esbuild。esbuild 仅用于打包，服务端由 VJSX 执行。

```sh
make build WITH_VAULT=1 WITH_PASSKEYS=1 WITH_DB=0
ESBUILD=/path/to/esbuild sh examples/auth-passkey/build.sh
```

默认使用保留域名 identity.example.test。实际安装前将 server.mjs 的 origin 和 app.json 的 managed_public_host 改为自己的 HTTPS 来源及主机名后重新打包。用 Workbench 安装 dist 目录，保持安装 ID 和托管存储不变。为进程设置绝对路径 VHTTPD_WORKSPACE_DIR，里面的 master.key 必须是仅服务账号可读的 32 字节随机密钥的十六进制表示。已有安装必须沿用原密钥。将 HTTPS 入口转发至本地 18957 端口。

## 验证

保留示例的测试域名，设置 CHROME_BIN 和 ESBUILD 为可执行文件的绝对路径，在仓库根目录运行以下命令。两个测试分别建立临时安装，使用 Chromium 的虚拟认证器，浏览器请求只转发给回环地址。

```sh
bash examples/vman-auth/tests/device.sh standalone
bash examples/vman-auth/tests/device.sh legacy
```

standalone 用新接口注册、退出并重新登录。legacy 仅在临时包中替换注册路径，使旧 managedAccess 写入账号与公钥，再用新 auth 接口登录，核对账号 ID。两者都不运行 VMan 服务。
