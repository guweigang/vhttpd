# Cue 任务书 · vhttpd v0.9.7 Linux CPU、调度、IPC 与内存诊断

请独立采集服务端证据，回答三个问题。CPU 主要花在哪些调用栈？P99 较高时哪些线程处于等待或抢占状态？PHP Worker 连接复用、编解码和 SQLite 各有哪些可验证的成本？请按证据强弱排列，不能仅凭函数名定因。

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

## C1 环境及无探针基线

先执行以下权限探测并报告可用能力。仅使用获准的诊断权限，限制到本次测试进程。不更改主机安全配置，不采集系统全局事件。无法访问硬件计数器时试软件事件；perf 不可用时保留 pidstat 和 /proc 数据及原始错误，不把推测写成采样结论。

```bash
uname -a
lscpu
cat /proc/sys/kernel/perf_event_paranoid
cat /sys/fs/cgroup/cpu.max /sys/fs/cgroup/memory.max
perf --version
perf stat -e task-clock,context-switches,page-faults -- sleep 1
file "$VHTTPD_BIN"
readelf -n "$VHTTPD_BIN" | grep 'Build ID'
ps -T -p "$PID" -o pid,tid,comm,psr,pcpu
pgrep -P "$PID" -a
```

- 先测试 `/fixed`、`/js-json`、`/php-json`、`/php-sql`，再补两个文本路由及静态文件。确认 PHP Worker 的真实 PID、父子关系和进程数，不能把压测客户端算进服务端。检查子进程 CPU 亲和性。
- 与 Muse 采用相同负载。有可用结论时复用其推荐工具；否则先用 CPU 0 的单线程 wrk，总并发 64，记录客户端占用和可能限速。例：`taskset -c 0 wrk -t1 -c64 -d60s --latency --timeout 5s http://127.0.0.1:18097/php-json`。另做并发 8 和 128 的对照，保持其他变量不变。
- 每种探针单独开启，和无探针基线配对。负载先预热，确保采样窗口完全落在稳态内；可持续发压 90 秒，中间采 60 秒，按同窗口成功请求数归一化。另跑至少一组相同绝对请求速率的对照。报告采样前后吞吐和 P99 变化，观察到扰动时不要把采样轮当成性能基线。

## C2 CPU 热点和调用栈

以下片段在服务运行且负载已预热时单独使用，每次改为新的输出文件名。对主服务和 PHP 进程组分开采样，`TARGET` 为已核实的单 PID 或逗号分隔的同组 PID。记录线程继承设置，避免重复计数。

```bash
TARGET="$PID"
perf stat --no-inherit -p "$TARGET" -e task-clock,context-switches,cpu-migrations,page-faults,cycles,instructions,cache-misses -o "$D/stat.txt" -- sleep 60
# 下一轮，单独记录用户态 CPU 栈
perf record --no-inherit -e cpu-clock:u -F 99 -p "$TARGET" --call-graph dwarf,8192 -o "$D/perf.data" -- sleep 60
perf report -i "$D/perf.data" --stdio --no-children >"$D/self.txt"
perf report -i "$D/perf.data" --stdio --children >"$D/inclusive.txt"
perf script -i "$D/perf.data" >"$D/stacks.txt"
```

交付按场景和进程拆分的 Top 20 自身/包含子调用占比、符号化调用栈、丢样率、未知符号比例和火焰图。重点关注 HTTP 解析与写回、路由、日志、内存分配、锁、QuickJS、序列化、Unix Socket、PDO 和 SQLite。计算 CPU 时间/成功请求、指令/请求、IPC（每周期指令数）。包含子调用占比不能相加。

若发布包缺少符号，先保留原包基线。可以用同提交、锁定工具链、同生产优化、Boehm GC 单独构建带调试信息的副本，保留编译行、生成 C、Build ID 和依赖。核对副本和发布包的性能差异，分开出表。不能把不同 Build ID 的符号直接套到原包上。

## C3 调度、等待和 Unix Socket

- 分别记录主进程各线程和 PHP 进程的 CPU、主动及被动切换、运行队列等待。使用 `pidstat -t -u -w -p "$TARGET" 1 60`，或定时读取对应任务的 `/proc/<pid>/task/<tid>/schedstat`、`status` 与 `wchan`，按时间差统计。若能合法采集进程范围的调度事件，再补充就绪到运行的等待分布。
- 在独立短窗口使用 `timeout -s INT 10s strace -f -c -p "$PID" -o "$D/syscalls.txt"`，仅统计调用次数、失败数和耗时。确认跟踪已解除，核对窗口成功请求数；不要采集读写载荷。高扰动时缩短窗口并记录误差。PHP Worker 单独测。拒绝附加时保留错误，改用 /proc 和连接快照。
- 比较 connect、accept、close、read/write、recv/send、poll/epoll、futex、mmap/munmap 的每千请求次数及 CPU 成本。关联测试进程持有的 FD 和 Unix Socket inode，区分客户端 TCP 与后端 Unix Socket，分清新建、复用和回收。仅凭 close 总数不能判定 Worker 每请求建连。
- 对 `/php-json` 与 `/php-sql` 检查工作分布、空闲 Worker、数据库调用和等待。对 `/js-json` 对照不同并发下执行时间、上下文切换和 GC。CPU 火焰图只反映运行时间，futex 可能是空闲等待，需要多种证据验证。

## C4 内存和交付

每秒采样 RSS、线程、FD、轻重缺页，每 10 秒采集进程自身 smaps_rollup 中的 PSS、私有脏页与匿名内存。重点场景额外运行 10 分钟，再空闲 2 分钟。记录平台期、峰值和回落。区分主进程 Boehm GC、QuickJS 与 PHP 内存，不能由 RSS 单独推断 GC 暂停。可选 GC 统计只在单独诊断轮启用。

先反馈权限和符号可用性。最终提供 `cue-report.md`、`runs.csv`、按 run_id 分组的采样文件、火焰图、命令和配置、符号与构建清单。每个热点给出受影响路由、占比或绝对成本、对照数据、可替代解释、下一步最小验证实验。明确哪些结论受客户端饱和、符号缺失或采样权限影响。
