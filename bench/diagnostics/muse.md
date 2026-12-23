# Muse 任务书 · vhttpd v0.9.7 吞吐、尾延迟与扩展效率

请独立完成压测并交付可复验的原始结果。首要问题是原报告约 1 万 QPS 的平台期是否受单核客户端限制，以及在哪个并发区间 P99 开始上升。不要预设 Node、PHP 或 vjsx 的胜负。

## 共同基线和启动方式

请在独立 Linux x86_64 测试机上完成。只测自己启动的本地测试服务，保留原始证据，不改产品代码、不推送、不发布。两套任务可以在不同主机并行，在同一台机器上要错开。跨机器结果只比较趋势。

**固定目标为正式版 [v0.9.7](https://github.com/guweigang/vhttpd/releases/tag/v0.9.7)，源码必须是 `2bab3da1fc4fd6a59e55eebef2bd1fbf03515113`。** 旧报告的 `d28b5e57` 只作背景。下载 `vhttpd-linux-amd64.tar.gz`、`SHA256SUMS`、`release-manifest.json`，核对压缩包和清单中的提交号。保留原生依赖目录。分别记录压缩包和解压后可执行文件的 SHA256，二者不能混用。准备同一标签的源码供 PHP Worker 使用，按仓库说明装好 PHP CLI、PDO SQLite 和 Worker 的 Composer 自动加载文件。用 Python 3 运行附件中的两个脚本。

记录 UTC 时间、内核、CPU 型号和拓扑、内存、CPU 亲和性、cgroup 配额及节流、虚拟化、系统负载、PHP/SQLite 版本、opcache/JIT、工具版本、日志级别。优先复用 Ubuntu 24.04、8 逻辑核、PHP 8.3 环境。CPU 编号按实际允许集合调整。留意超线程兄弟核、steal 和文件系统写入。只使用合成数据。

以下为 Bash 示例，在源码根目录运行。提前设置 `KIT` 为附件解压目录，`VHTTPD_BIN` 为解压后程序绝对路径。每个配置使用新目录，关闭上一实例再换配置。为每次采集保留独立输出文件。

```bash
set -eu
test "$(git rev-parse HEAD)" = 2bab3da1fc4fd6a59e55eebef2bd1fbf03515113
test -x "$VHTTPD_BIN"
sha256sum "$VHTTPD_BIN" "$KIT/fixture.py" "$KIT/check.py"
"$VHTTPD_BIN" --version
D=$(mktemp -d /tmp/vh97.XXXXXX)
echo "$D"
python3 -B "$KIT/fixture.py" "$D/app" --repo "$PWD" --port 18097 --workers 7
unset VHTTPD_HTTP_PROFILE_EVERY
VHTTPD_LOG_LEVEL=warn taskset -c 1-7 "$VHTTPD_BIN" --config "$D/app/server.toml" \
  >"$D/server.out" 2>"$D/server.err" &
PID=$!
trap 'kill -TERM "$PID" 2>/dev/null || true; wait "$PID" || true' EXIT
for i in {1..90}; do
  kill -0 "$PID"
  if curl -fsS --max-time 2 http://127.0.0.1:18097/fixed >/dev/null 2>&1; then break; fi
  sleep 1
done
python3 -B "$KIT/check.py" --port 18097
ps -o pid,ppid,psr,comm -p "$PID" --ppid "$PID"
# 预热和采样放在这里，结束后执行下一段。
```

```bash
kill -TERM "$PID"
rc=0; wait "$PID" || rc=$?
trap - EXIT
echo "server_exit=$rc"
```

确认子进程和监听端口均已释放，记录退出码。主动 SIGTERM 时上版观察到 143。脚本生成的 HTTP/1.1 回环服务同时配置 PHP 和 vjsx，`--workers` 同时设定两者并行度。每轮只压一条路由。固定 128 字节响应，禁用客户端自动重试、压缩及流水线，保持连接复用，记录实际复用率。保留事件日志设置和大小，不要只在部分轮次关闭日志。基线用 7 个服务 CPU、7 个 Lane/Worker、总并发 64。先预热 15 秒，正式测量 60 秒，每个关键点至少 3 轮，报告中位数及最小值和最大值，误差大则加到 5 轮。记录每轮请求数、成功数、状态码、传输错误、超时、响应长度和语义校验结果、QPS、P50/P95/P99、CPU、RSS、FD、线程和上下文切换。使用唯一 run_id 关联服务、负载与采样日志。

| 路由 | 负载 |
|---|---|
| `/fixed`、`/asset.txt` | 固定响应、静态文件热缓存 |
| `/js-text`、`/js-json` | vjsx 异步处理，文本、JSON |
| `/php-text`、`/php-json` | PHP 常驻 Worker，文本、JSON |
| `/php-sql` | 每个 Worker 独立的内存 SQLite 计数器，每次 UPDATE 后 SELECT 并返回定长 JSON |

丢失版本证据、异常退出、错误响应或资源竞争的轮次单列并重跑。不能把抽查当成逐请求校验。错误率非零、缺少权限、丢采样和不可测的指标都要明示。不要将各轮分位数平均后当成全局分位数。不要提交凭据、环境变量全集、请求正文、私有主机地址或未脱敏的采样数据。

## M1 先证明客户端有余量

1. 用原 Node.js keep-alive 脚本复现 `/fixed`、`/js-json`、`/php-json`。记录客户端每核占用、事件循环延迟、GC、发出与完成速率。拿不到旧脚本时写明差异，交付替代脚本和依赖锁。
2. 同一条路由用 wrk 和 oha 中至少一个独立实现交叉验证。确认是否保持连接、超时、状态码、正文长度抽查，以及分位数口径。wrk 默认输出不含全部分位数，另补带直方图的客户端或 Lua 结束回调；不要在热路径解析每个 JSON 而不测开销。
3. 对照客户端 1、2、4 核和 1、2、4 个进程，总并发始终为 64，再在 128 复核。8 核同机时把服务固定为 CPU 4–7 和 4 个 Worker/Lane，客户端使用 CPU 0、0–1、0–3。切勿为增加客户端核数同时减少服务核数。与 7 核基准分表。
4. 按轮次轮换顺序。多进程必须同步起止，按共同时间窗汇总成功数，合并原始直方图。额外客户端资源仍能稳定提高吞吐、服务端尚有空闲时，优先排查客户端。连续两档提升不足 5% 且客户端有余量，才把该负载作为后续参考。5% 仅为排查提示，结合轮间波动判断。
5. 如果单核客户端确实打不满 7 核服务端，换专用压测机和隔离测试网络，记录 RTT、带宽、丢包和访问控制。未经许可不要开放外网监听。无法提供独立机器时，保留 4 核可验证结果，明确 7 核结果的下界性质。

```bash
url=http://127.0.0.1:18097/js-json
taskset -c 0 wrk -t1 -c64 -d15s --timeout 5s "$url"
taskset -c 0 wrk -t1 -c64 -d60s --latency --timeout 5s "$url" >"$D/js-json-r1.txt" 2>&1
```

## M2 定位公共路径与并行瓶颈

- 七条路由全部跑基准。另用锁定的 V 版本和 Boehm GC 构建最小原生 veb 服务，只返回相同 128 字节文本，交付源码和构建行。记录不同日志、HTTP 头、线程模型和编译参数。如果原生基线缺失，仍完成其余项。
- 重点扫描 `/js-json`、`/php-json`、`/php-sql`。服务 CPU 固定，Lane 或 Worker 分别选 1、2、4、7、8、12，总并发 32、64、128。先每点 1 轮筛选，再对 1、7、最高吞吐、尾延迟转折点和波动异常点补足 3 轮。变更服务配置后重启并重新预热。
- 另做固定 7 Lane/Worker、只改变服务核数 1、2、4、7 的对照。报告同一并发的加速比 QPS(N)/QPS(1)、并行效率、每千次成功请求 CPU 秒和 P99。区分核数扩展和 Worker 数扩展。
- 从 /fixed 到静态文件、文本到 JSON、PHP JSON 到 SQLite 逐项对照。差值只作为调查线索，不能直接等价为某段函数的耗时。SQLite 用例还有数字格式化等差异。

## M3 验证尾延迟和横向对照

- 闭环峰值之外，用可记录计划发出时间和实际延误的固定速率客户端，在各自稳定吞吐的 50%、75%、90%、100% 下跑 JSON 路由，记录未发出请求、排队、拒绝、超时和 P99。明确是否修正 coordinated omission。保留负载撤除后 60 秒的恢复记录。
- 对照 Node.js 原生 HTTP、Express 和 Fastify，沿用同一 Node 版本与依赖锁、7 个服务 Worker、相同实际并发和响应语义。分别测文本、JSON、内存 SQLite，vjsx 未提供相同 SQLite 场景时填 N/A。核实各 Worker 分流是否均衡，报告 PDO 与 Node 绑定版本。资源不足时先交付 M1、M2。
- 提供 Node 和 vhttpd 在相同**绝对到达率**下的 P99，避免比较一方已过载而另一方未饱和的结果。

## 交付物

先发 M1 的结论和推荐压测命令，供 Cue 复用。最终交付 `muse-report.md`、`runs.csv`、逐轮客户端日志和延迟直方图、环境清单、全部脚本和可复跑命令。图表至少包括客户端扩展、服务端扩展、QPS–P99 曲线，标出轮间范围。报告首页回答三件事：客户端是否限速、稳定工作区间、最值得追查的三处瓶颈及反证。不得用旧 d28 数据补缺。
