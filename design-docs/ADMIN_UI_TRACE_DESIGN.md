# vhttpd Admin UI 信息架构与 Trace 数据模型

© Bullsoft.org · 2026-12-17

本文细化 [Admin 控制面设计](ADMIN_CONTROL_PLANE_PLAN.md) 和 [Pipeline 路线图](PIPELINE_ROADMAP.md) 的运行诊断部分。范围是一个已连接实例。Workbench 管理环境、部署、启停与登录，Admin UI 读取当前实例、诊断请求并沿用现有配置草稿流程。

## 用户从哪里开始

以「订单 API 偶发 403」为例。值班者先在总览看到近期错误，进入 Pipeline 找到网关路由，从真实样本进入 Trace。看到 gateway.api 转到 api.orders 后发生请求头校验失败，再从入口模拟带测试头和不带测试头的请求。确认原因后可以查看配置来源。任何跳转都不自动发送业务请求或发布配置。

| 分组 | 页面 | 要回答的问题 | 主要入口与下一步 |
| --- | --- | --- | --- |
| 运行 | 总览 | 当前需要处理什么 | 连接状态、待生效配置、近期异常、项目累计摘要、最近管理操作。异常进入对应路由列表 |
| 运行 | 拓扑 | 谁连接谁 | 编译计划按入口、管线、转换、出口和引擎排列。区分内部监听器、TCP、Forward 目标和 Proxy 引擎。选中入口可去模拟或查样本 |
| 诊断 | Pipeline | 现在如何分发 | 普通 HTTP 规则、窗口统计、配置来源和 Explain。选择入口与路由后可进入 Trace |
| 诊断 | Trace | 某次请求实际经过哪里 | 按监听器和管线选择近期错误或保留样本。详情显示定位编号、状态、实际路径、瀑布图、耗时组成、日志入口 |
| 诊断 | 指标 | 哪个资源有压力 | 执行器负载、累计计数和趋势。区分项目业务范围与管理监听快照 |
| 诊断 | 日志 | 当时记录了什么 | 按应用、来源筛选，支持按定位编号查找已加载的请求完成日志。管理操作保留在单独的操作记录页 |
| 管理 | 项目配置、Relay、操作记录 | 修改了什么，何时生效 | 延续校验、发布、重启检查与回滚路径，诊断页只读 |
| 高级 | 源码、草稿、配置参考、原始快照 | 如何作深入核对 | 保留已有工具，图节点明细归入拓扑 |

### 页面结构与品牌

侧栏顶部显示 vhttpd Admin UI，在 vhttpd 同一行放置 [官网 ↗](https://vhttpd.dev/) 入口，第二行显示 Admin UI。侧栏底部使用 [© Bullsoft.org](https://bullsoft.org/) 标明版权归属。两个链接均在新窗口打开，禁止发送管理页来源地址。

每页使用一个带标题的 section。产品名为 h1，页面名为 h2，面板标题为 h3，面板内的小节为 h4。页面名同时用于浏览器标签和无障碍区域名称。标题栏根据说明文字和按钮自动增高，窄屏允许按钮换行。页面切换复用同一组刷新和配置操作，避免重复绑定。

### 三类证据

- **计划**读取 `/admin/runtime/graph`。边只表示配置引用，禁止由图推断在线状态。Forward 的出口仍是监听器，可能继续分流。不得把上游 URL 里的凭据放入节点。
- **模拟**调用 `POST /admin/http/explain`，按当前已加载的规则解释第一个失败条件、静态策略与出口。Proxy 停在引擎，未知运行结果保持未知。只传用户手填的测试数据。历史样本只带入入口和方法，不恢复请求头、路径或请求体。
- **实测**只使用已完成的请求。入口计数一次，Forward 下游作为子调用。静态配置随时可能变化，不能用当前图补齐历史记录。用文字及形状同时表示选中、失败、不可用，窄屏按列表、详情顺序排列。

### 导航与状态

页面切换保留内存中的筛选，身份失效清空诊断结果。用二元组 `[listener_id, pipeline_id]` 过滤，空管线可代表默认处理。列表刷新的响应必须与当前查询一致，旧响应禁止覆盖新筛选。仅在用户选择具体管线时请求其样本，不对所有路由并发查询。日志按需读取，禁止自动拉取整项目日志作为总览依赖。区分未登录、加载中、读取失败、窗口内无样本、记录已淘汰及旧版本缺少字段。所有诊断入口均沿用 Admin 认证。结果文本转义，模拟参数和日志不写入地址栏或本地存储。

## 首期数据契约

保持原有响应兼容，使用已有 `/admin/runtime` 各监听器的 `recent_errors` 与 `GET /admin/http/requests?listener=gateway&pipeline=gateway.api&window=300&min_ms=1` 的 `requests[].request`。页面先按入口和定位编号去重，同一份记录可同时出现在两个来源。下例为示意，省略了阶段汇总字段。

```json
{
  "observation_id": "http-1797451200000000",
  "pipeline_id": "gateway.api",
  "method": "GET",
  "status": 403,
  "at_unix": 1797451200,
  "duration_ms": 2,
  "duration_us": 2470,
  "rejection": "required_header",
  "hops": [
    {"listener":"gateway","pipeline":"gateway.api","egress":"listener:api","start_us":0,"duration_us":2470},
    {"listener":"api","pipeline":"api.orders","egress":"adapter:orders","start_us":310,"duration_us":1800}
  ]
}
```

| 字段 | 约定 |
| --- | --- |
| observation_id | vhttpd 本机生成，响应头 `x-vhttpd-observation-id`，用来定位样本和完成日志。外部传入的 request_id、trace_id 可能重复，不能充当本机主键 |
| listener、pipeline | 外层按入口聚合，应用日志保留最终处理管线。未匹配时管线可为空 |
| at_unix、duration_ms、duration_us | 完成时墙钟秒数用于筛选。时长取单调时钟，保留原整数毫秒字段，新增微秒用于快请求。范围覆盖 HTTP 处理，不含客户端网络耗时 |
| hops | 仅记录普通 HTTP Forward 路径，按进入顺序，最多 8 次转发、9 个节点。egress 表示选中规则的配置出口，策略拒绝时不能推断出口已执行 |
| start_us、duration_us | 相对入口的开始偏移与包含子调用的耗时。第一行覆盖整次请求。下游区间嵌在父区间内，父子时长不可相加。无时间字段时仅呈现路径 |
| rejection | 已观测的拒绝类型，如 required_header、denied_query、body_limit。不得从 403 猜测原因 |
| stages | 保留排队、VJSX、Adapter 与未细分耗时汇总和 observed 标志。缺测显示未采集。汇总缺少时序，只画占比，不绘制伪造的时间区间 |

最小时间单位以下的值可以为零。绘制前验证时长非负、父子包含和偏移顺序。旧版、缺失或无效区间回退到路径及汇总。无 Forward 时仅有请求总耗时。日志沿用 `GET /admin/logs` 的 application、source、limit 过滤，新增可选 observation_id 字段。受保留窗口影响，找不到日志不能证明请求没有发生。

### 保留与开销

当前每个监听器保留最近 20 条错误，每条路由最多 50 条耗时至少 1 ms 的记录，路由键上限 512 后归并到 @overflow。请求详情支持 60、300、900 秒窗口。错误可能短于 1 ms，不能仅依赖慢请求接口。环形缓冲区随进程重启清空，应用日志有独立保留策略。持续统计全量计数；采样数据不用于估算错误率。热路径只保留有界的标识、枚举和单调时钟读数，完成后复制到已有样本，不保留请求对象。禁止记录原始 URL、查询值、Cookie、令牌、请求体和 SQL 参数。

## 后续通用 Span 模型

当需要并行子调用、队列切换、数据库和远端调用时，线性 hops 不足以描述树形结构。以下为目标契约，首期不对外宣称已支持分布式追踪。

| 实体 | 标识与属性 | 约束 |
| --- | --- | --- |
| Trace | trace_id、instance_id、boot_id、observation_id、plan_revision、started_at、duration_us、sample_reason、truncated | trace_id 为校验后的 16 字节十六进制标识或本机新生成。实例、进程代次与观测编号联合定位本机片段 |
| Span | span_id、parent_span_id、kind、name、start_us、duration_us、outcome、error_code | 8 字节十六进制标识，根无父节点。kind 可为 ingress、route、policy、transform、forward、queue、engine、proxy、db、response。并发子区间允许重叠 |
| Link | trace_id、span_id、relation | 异步投递和跨实例关联使用显式链接。跨机器单调时间不能直接比较 |
| Attributes | listener_id、pipeline_id、engine_id、adapter_id、policy_id、协议和状态 | 仅允许低基数标识，排除外部任意文本和秘密。详情按需取回，列表只返回摘要 |

计划采用受限内存中的头部采样与错误、慢请求优先保留。设置单请求 Span 数、实例字节预算和保留时间，超出后标记截断并计数。父节点自身耗时用父区间减去子区间并集。先支持本机树，再考虑跨进程上下文传递及导出；现有 tracing 配置字段本身不代表导出已实现。

## 分期与验收

1. 本期拆分导航，集中拓扑和 Explain，接通错误与路由样本、实际 Forward 时间轴、日志定位。保留原配置编辑、Relay、操作记录和 Workbench 登录。侧栏保留 © Bullsoft.org。
2. 下一期完善路由冲突提示、策略与引擎级 Span、采样预算、基于实例代次的检索。
3. 后续评估分布式传播、脱敏导出及跨实例 Trace，单独验证资源消耗和权限边界。

验收覆盖同进程 403、跨进程 Proxy、无采样、旧版字段、过期记录、并发筛选、未授权、布局收窄、表单状态和未提交草稿。比较入口计数与日志，确认 Explain 不产生业务请求，切换页面不会重复提交。
