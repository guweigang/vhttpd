# HTTP 分阶段诊断

正式版 v0.9.7 用来跑 [Muse 吞吐对照](muse.md) 和 [Cue 系统采样](cue.md)。以下内部埋点需要用包含本次改动的源码重新构建，不能给旧二进制直接打开。

在进程启动前设置 `VHTTPD_HTTP_PROFILE_EVERY=N`。未设置、0 或非法值关闭，1 采集全部普通 HTTP 请求，100 按服务端 observation ID 的哈希选取约 1%。采样按请求选择，不保证每 100 个请求恰好 1 条。WebSocket 升级不采集。关闭时不为细分阶段创建 map、不读取额外的阶段时钟，仍有分支判断。原有管理端统计不依赖采样开关。

在仓库根目录执行，需要 Python 3、PHP CLI、PDO SQLite 和仓库的 PHP Worker。

```bash
make build
python3 -B bench/diagnostics/check.py --test-binary ./vhttpd
D=$(mktemp -d /tmp/vh-profile.XXXXXX)
echo "$D"
python3 -B bench/diagnostics/fixture.py "$D/app" --workers 7
VHTTPD_LOG_LEVEL=warn VHTTPD_HTTP_PROFILE_EVERY=100 ./vhttpd --config "$D/app/server.toml" 2>"$D/profile.log"
```

在另一终端运行 `python3 -B bench/diagnostics/check.py` 校验 7 条路由，然后针对单一路由施加稳定负载。将上一步输出的临时目录赋给 D，测试结束后执行：

```bash
python3 -B bench/diagnostics/summarize.py "$D/profile.log" > "$D/profile.csv"
```

每个被选中请求向 stderr 同步写入一条带 `[http.profile]` 前缀的 JSON，独立于普通日志级别。只记录服务端 observation ID、监听器、入口 pipeline、HTTP 状态、总耗时和各阶段耗时。可以根据响应头 `x-vhttpd-observation-id` 辅助关联，不保证跨进程唯一。原有其他日志可能包含业务字段，外发前单独提取并检查。限定采集时长，避免慢管道阻塞和磁盘增长。建议做关闭、1/100、关闭的同负载对照，另测开启与旧正式版的差异。全量只用于短时复现。

| 字段 | 单位均为纳秒，未执行的阶段不填 |
|---|---|
| total_ns | vhttpd 开始路由到完成观察入口的墙钟时间，不含 veb 接受连接和原始 HTTP 解析、观察日志落盘与客户端网络耗时 |
| request_prepare | 获取客户端地址、请求标识、路径、查询和请求头处理 |
| route_match / pipeline_plan | 匹配规则、生成分发计划 |
| dispatch | 执行器分发总时间，包含下列 Worker 或 vjsx 子阶段 |
| worker_select / worker_connect | 选择和排队、获取连接及租约初始化。连接可能复用 |
| worker_encode / worker_write | Worker 协议编码、写入请求帧 |
| worker_first_frame / worker_decode | 等待并读取完整首帧、解码。首帧时间含 Worker 执行和调度，流式后续帧不计入 |
| vjsx_queue / vjsx_prepare / vjsx_request | Lane 等待、准备和按需初始化、构造 JS 请求对象 |
| vjsx_handler / vjsx_promise / vjsx_response | 调用处理器、等待 Promise、转换响应及临时对象清理 |
| vjsx_finish / vjsx_gc | 结束本轮、归还 Lane 等。gc 是 finish 内显式 QuickJS GC 的子区间，不涵盖内部自动 GC 和 Boehm GC |
| adapter | 已有响应适配区间的并集。普通执行器响应还细分下列阶段 |
| response_prepare / response_event / response_render | 处理缓存及日志字段、发送 http.request 事件、生成响应头与调用 veb 文本响应。最后一项不代表网络已发完 |

嵌套、内部转发和重试按阶段累加，父子阶段不能相加。固定响应、静态资源和提前失败有不同的路径。CSV 按 listener、pipeline 和状态分组，单位转为微秒，observed 是实际出现该字段的次数，分位数用最近秩。tail_mean_us 为按总时间排序最慢 1% 请求中出现该阶段的平均耗时。结合 tail_observed 判断覆盖，不要把各阶段 P99 相加。汇总工具将样本读入内存，长测按时间段切分。样本太少时不推断尾延迟。
