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

`vxcloud` 是一个标准的 `vhttpd` 可安装应用插件（附带 `app.json` 与 `component.toml`），基于 PostgreSQL 与 `vhttpd` 通用多会话鉴权 Relay 底座，为邀测开发者提供多租户微信小程序云函数、JSONB 文档数据库、云存储、环境变量与真机 Takeover 断点联调能力。

- 详细架构与协议设计见 [vxcloud 架构设计与通用鉴权 Relay 平台方案](../../design-docs/VXCLOUD_RELAY_PLATFORM_PLAN.md)。
- 与现有单应用兼容层 [vhttpd 自托管微信云函数兼容层](../wechat-cloud-functions/README.md) 完全解耦，零影响生产服务。

## 1. 运营者 / 站长安装步骤（Workbench · SSH）

1. 在目标 PostgreSQL 库应用建表脚本（幂等）：
   ```sh
   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f examples/vxcloud/schema-vxcloud-pgsql.sql
   ```
2. 在宿主运行环境的 `vhttpd.toml` 一次性配置 PostgreSQL 资源与多会话动态鉴权 Relay Hub（参考 `host-example.vhttpd.toml`）：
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
   - `VXCLOUD_PUBLIC_BASE_URL`（公网 HTTPS 域名，如 `https://vxcloud.example.com`）
   - `VXCLOUD_RELAY_URL`（公网 WSS Relay 地址，如 `wss://vxcloud.example.com/relay`）
   - `VXCLOUD_ADMIN_TOKEN`（管理员生成邀请码用）
5. 通过管理员 API 生成邀测邀请码：
   ```sh
   curl -X POST https://vxcloud.example.com/api/admin/invites \
     -H "Authorization: Bearer $VXCLOUD_ADMIN_TOKEN" \
     -H "Content-Type: application/json" \
     -d '{"code":"BETA-001","maxUses":10,"note":"首批邀测"}'
   ```

## 2. 邀测开发者接入步骤（Workbench · Relay 协议）

1. 打开 `https://vxcloud.example.com/console`，凭邀请码注册并登录。
2. 创建项目与环境（例如 `dev` / `prod`），填写自己小程序的 `WECHAT_APP_ID` 与 `WECHAT_APP_SECRET`（服务端加密保存），生成 Workbench Access Token（PAT）。
3. 打开通用 **vhttpd Workbench** → 添加远端目标 → 连接协议选择 **Relay（Token 鉴权）** → 填入 Relay 地址与 Token。
4. 选中目标环境 → 关联本地云函数目录（包含 `cloudfunctions/<name>/index.js`）→ 点击「预览并部署」即可秒级零停机上线，并支持版本回滚、应用变量、调用日志与真机 Takeover 联调。
5. 小程序端沿用现有 `client/vhttpd.js`，只需设置 `baseURL: 'https://vxcloud.example.com/v1/<env_id>'`。
