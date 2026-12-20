# 稳定版发行摘要

推送稳定标签时，`release.yml` 在各平台验收通过后生成 GitHub Release 正文。恢复发布也使用原构建的提交号，刷新本次 CI 创建的草稿。已公开的 Release 和其他草稿受原有发布保护。

Runtime 和 Workbench 分别选择版本号低于本版、且提交属于本版历史的最高已发布稳定版本。草稿、预发布版、开发标签和未发布的标签不作为基线。首次发布从仓库起点统计。摘要按产品路径筛选，完整比较链接保留仓库全部差异。

默认按提交标题分类，每类最多展示 12 条，保留原语言和提交链接。合并提交和单纯的版本准备标题不重复展示。Runtime 会比较两端源码中显式声明的 TOML 字段和直接读取的环境变量名称。这项检查无法推断默认值变化、动态配置或完整的迁移步骤。

## 编写用户可见的变化

可以在提交信息末尾加以下 Git trailers，和正文之间留一个空行。使用 squash 合并时，请保留在最终提交中。

```text
feat(proxy): share response budgets across listeners

Release-Note: 多个监听器共享代理响应缓冲预算，耗尽时返回 HTTP 503。
Upgrade-Note: 大响应较多的服务可通过 VHTTPD_PROXY_BUFFER_MIB 调整预算。
```

`Release-Note` 替代该提交的标题。`Upgrade-Note` 独立放在升级注意事项中。两者均可重复，按纯文本处理。建议写明用户会观察到的行为以及需要调整的配置。

## 发布前预览

在含完整历史和标签的候选提交上，使用已登录的 GitHub CLI 只读查询发布历史。把示例标签改成与当前源码版本一致的值。预览不会创建标签、草稿或安装包。

```sh
GITHUB_REPOSITORY=guweigang/vhttpd GITHUB_REF_TYPE=tag \
  GITHUB_REF_NAME=v0.9.7 GITHUB_SHA="$(git rev-parse HEAD)" \
  python3 scripts/ci/publish_release.py notes
```

运行发布测试无需访问 GitHub。

```sh
python3 -m unittest discover -s scripts/ci -p 'test_*release*.py'
```
