> 历史实验，已退出默认交付。普通开发请使用微信开发者工具。本页部署步骤依赖旧版控制台及 Relay 路由，不适用于当前默认配置。

# 微信云 0.7.0 · 云端真机预览中心

控制台默认打开云端模式，也可手动切回本地 Workbench。云端构建机只需要 Linux、Node.js 22、Docker 和网络，不需要微信开发者工具。手机经微信合法 HTTPS 域名访问 vhttpd，开发电脑完成源码同步后可以关机。

## 运行结构

- 控制台通过同源 `/api/console/preview/cloud` 管理预览。生成和删除复用 VMan 写操作验证。生成、续期、换码、停止、删除和源码提交写入现有 PollyDB 操作审计。构建发起记录表示任务已接受，结果以会话中的 ready 或 failed 为准。
- Workbench PAT 通过 `workbench/remote/preview.source` 上传完整客户端快照，需要 deploy 权限。仅允许当前用户拥有的 active、名称为 dev、有真实 AppID 和登录凭据的环境。服务端解析用户、项目、环境、AppID，客户端无法指定其他人的密钥路径。
- vhttpd 只访问本机 Worker 的固定回环端口。Worker 按上述四项标识分区，负责加密密钥读取、源码存储、任务和设备状态。每个构建通过标准输入把一份源码和一把密钥送入独立容器，使用官方 `ci.preview()`。不运行项目安装脚本，不开放自定义构建命令。密钥文件位于小程序目录外，只存在于容器临时盘，模式 0600。容器只回传图片，编译器原始输出不返回控制台。
- 手机只访问 `/preview/<会话标识>/auth/login`、`functions/*`、`storage/*` 和已配置的 `realtime/ticket`。微信登录码和配对码分别校验。设备只拿到独立的随机令牌，原始微信云会话留在服务端。已签发的存储下载链接仍遵循原签名有效期，已建立的业务 WS 连接遵循原 WS Hub 策略。停止预览会拒绝后续网关请求，不会回滚已执行的业务操作。
- 单机单 Worker，最多 2 个并行构建，同 AppID 串行，单次上限 180 秒。源码和密钥持久化，二维码、配对码、最近 200 条事件和设备会话仅在内存里，Worker 重启后需重新生成。联调初始 60 分钟，每次增加 30 分钟，最长 4 小时。上游微信登录过期时需要重新配对。联调续期不改变微信自身二维码的有效期。

## 部署到独立开发主机

从 examples/vxcloud 目录操作。先在微信公众平台为每个小程序下载代码上传密钥，将构建出口 IP 加入白名单，并配置小程序 request、downloadFile 合法域名。代码上传密钥与微信登录 AppSecret 是两种不同凭据。参见 [miniprogram-ci](https://www.npmjs.com/package/miniprogram-ci)。

1. 更新 app.mts、lib、console 和 component.toml，确保 Relay 已加载 preview.source 路由。配置 `VXCLOUD_PUBLIC_BASE_URL` 为同一个公网 HTTPS 源地址，不带路径。反向代理将 `/preview/`、`/api/console/`、`/v1/` 发给同一套 vhttpd，保留 Authorization、X-Preview-Code 头。禁止记录鉴权头、登录及配对请求体、扫码图片。原始源码与 vault 目录均不得暴露给静态文件服务或租户云函数。
2. 使用独立的低权限服务账号及专用 rootless Docker。限制容器网络只允许微信 CI 所需的外部服务与 DNS，禁止访问宿主机、内网、元数据服务和其他容器。网络名本身不实施出站过滤，需在部署侧配置出口防火墙。安装锁定的依赖只发生在制作镜像时。请勿给 vhttpd 进程授予 Docker 权限。

```sh
docker build --file preview-worker/Dockerfile --tag vxcloud-ci:2.1.31 .
```

3. 首次部署由管理员创建三个独立目录。以下路径仅为示例。密钥库主密钥以只读 secret 文件挂载，32 字节二进制，权限 0400 或 0600。单独生成 64 个小写十六进制字符作为回环鉴权令牌，用密钥管理系统分别注入 Worker 私密文件和 vhttpd 的 `VXCLOUD_PREVIEW_TOKEN`。轮换两端令牌时同步重启。不要重建已有 vault 主密钥，备份时将主密钥与加密文件分开。

```sh
export VXCLOUD_PUBLIC_BASE_URL=https://dev.example.org
export VXCLOUD_CI_VAULT=/srv/vx-preview/vault
export VXCLOUD_CI_KEY_FILE=/run/secrets/vx-vault-key
export VXCLOUD_PREVIEW_TOKEN_FILE=/run/secrets/vx-preview-token
export VXCLOUD_CI_SOURCES=/srv/vx-preview/sources
export VXCLOUD_CI_NETWORK=vx-ci-egress
export VXCLOUD_PREVIEW_PORT=21480
node preview-worker/server.mjs
```

仅向 Worker 授予 vault 读取和源码目录读写权限。使用独立管理员身份管理 vault。Worker 与 vhttpd 在同一台云服务器运行。端口只监听 127.0.0.1，不应转发至公网。vhttpd 侧只需要匹配的令牌和端口，不需要 vault 主密钥。未注入令牌时云端预览关闭。

4. 控制台「真机预览 → 同步源码与配置上传密钥」显示四项绑定信息。管理员在受信任终端按对应顺序导入。私钥通过标准输入读取，不粘贴到聊天、控制台或项目配置。

```sh
node preview-worker/vault.mjs import "$OWNER" "$PROJECT" "$ENV_ID" "$APPID" < /run/secrets/wechat-upload.key
```

密钥以 AES-256-GCM 加密，分区标识参与认证。更换上传密钥时先停掉已有联调，再对相同四项绑定重新导入。撤销使用 `node preview-worker/vault.mjs remove "$OWNER" "$PROJECT" "$ENV_ID" "$APPID"`，并在微信公众平台撤销旧密钥。删除密钥后网关拒绝新请求，Worker 的清理任务结束对应会话。

5. 在受信任的 CI 流水线或 Workbench 同步一次客户端，见 [CLI 接入](../cli/README.md#云端真机预览)。控制台核对源码版本和密钥状态后生成预览。需要重新编译才需更新快照。开发环境仍可能写入真实开发数据，请使用专用测试账号。

## 验证

```sh
cd preview-worker
npm ci --ignore-scripts --no-fund --no-audit
cd ..
node tests/preview-worker.test.mjs --compile
node tests/preview.test.mjs
POLLYD_BIN=../../../pollytree/build/pollyd bash tests/e2e-real.sh
```

编译测试以合成项目、本地临时密钥和模拟项目属性调用官方 getCompiledResult，检查产物中没有私钥。控制台及全链路测试模拟微信返回的图片。真实扫码验收还需实际 AppID、对应代码上传密钥、配置完成的合法域名和白名单。测试不会使用现网账号或发布任何版本。
