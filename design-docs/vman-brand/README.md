# VMan 微客部落品牌素材

源图保存在 `originals/`，独立于 Workbench 官网组件。下表中的文件保留了原始像素、透明度和编码。

| 源图 | 尺寸 | 用途 |
| --- | --- | --- |
| [透明主标](originals/vman-mark.png) | 2048 × 2048 | 官网、登录页和小尺寸图标的母版，可叠放在深浅背景上 |
| [深色图标](originals/vman-icon-dark.jpeg) | 2048 × 2048 | 深色圆角底展示稿，四角带白边，避免直接用作透明图标 |
| [横版组合标](originals/vman-lockup-wide.jpeg) | 2688 × 1512 | 白底图文组合，包含中英文文字，适合横版展示 |

## 已发布的图片

| 文件 | 尺寸 | 用途 |
| --- | --- | --- |
| [vman.png](../../examples/vman-site/vman.png) | 640 × 640 | 网页主标 |
| [favicon.png](../../examples/vman-site/favicon.png) | 64 × 64 | 浏览器标签页 |
| [vman-120.png](../../examples/vman-site/vman-120.png) | 120 × 120 | Google OAuth 徽标 |

官网组件在 [component.toml](../../examples/vman-site/component.toml) 中列出签名资源，在 [main.mjs](../../examples/vman-site/main.mjs) 中列出公开路径。更新品牌时，保留 AgentMail 和微信云各自的产品图标。

在本目录运行 `shasum -a 256 -c SHA256SUMS` 可校验三份源图。替换源图后用 `shasum -a 256 originals/* > SHA256SUMS` 更新清单。
