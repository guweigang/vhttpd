# Gateway 第二阶段 · Linux ARM64 验证

## 测试对象

以 main 的 `f5c8b43a` 和本次工作区修改为测试对象。该提交已有来源匹配。另以 `2252129b` 为引入来源匹配前的对照。测试不更改线上服务、DNS 或数据库。

- OrbStack Ubuntu aarch64，8 个虚拟 CPU，7.8 GiB 内存。源码由挂载工作区导出至 `~/gw-stage2-check`，避免使用宿主机可执行文件。V 编译器为 `/home/guweigang/v/v`，local-dev，0.5.3 c847bed。
- Linux 原生目录 `~/gw-stage2-check/.deps` 下的 VJSX 8569fa3、QuickJS 1be9d97。GCC 15.2.0，Clang 21.1.8。使用 `pkg-config --modversion openssl sqlite3 libpq mysqlclient` 验证构建依赖。
- 将 MaxMind 公开的 GeoIP2-Country-Test.mmdb 指定给 `VHTTPD_TEST_MMDB`，覆盖真实 MMDB 解析。未联网查询来源地址。
- 仓库的正式构建要求 Boehm GC。`make build WITH_DB=1` 使用 GCC、`VPHP_V_GC=boehm`，构建脚本验证了 GC 和内嵌资源。V 测试和用于缓存对照的调试构建使用 GCC、`-gc none`。路由微基准使用 `-prod -cc clang`。

## 回归范围

| 验证 | 结果 |
|---|---|
| `make test-php` | 11 个文件通过 |
| CodexBot 的 `vendor/bin/pest -c phpunit.xml` | 79 项通过，557 个断言 |
| `make test-e2e` | 默认套件通过，包含 214 项配置验收和 4 项 smoke 检查 |
| `python3 -B tests/e2e/http_background_dispatch_test.py` | 通过，涵盖慢请求、连接复用、顺序、过载与断连 |

测试使用已有 PHP vendor 依赖副本。默认 E2E 未启用需额外环境的外部数据库实查、已安装 WordPress 和 Headscale。来源路由、国家分区、可信代理链、拒绝响应、缓存绕过、HTTP 与 HTTPS 上传使用本地服务实际收发。

## 复现性能对照

在带有基线提交的 Git 工作区执行。等待编译和回归测试结束后依次运行，避免把它们的 CPU 开销计入结果。

```sh
export PATH="/home/guweigang/v:$PATH" VFLAGS="-gc none"
bash bench/gateway_match.sh f5c8b43a
GATEWAY_PAIRED=1 bash bench/gateway_match.sh f5c8b43a > /tmp/gateway-pairs-linux.txt
python3 -B bench/gateway_match_pairs.py < /tmp/gateway-pairs-linux.txt
bash bench/gateway_match.sh 2252129b
python3 -B bench/gateway_cache.py /tmp/vhttpd-policy-linux ~/gw-stage2-check/debug-vhttpd
```

缓存基线为上次保留的 Linux 调试程序（隐式按 IP 分区，SHA-256 前 12 位 `c30a13f3d100`）。该状态没有独立提交，不能用启用来源策略后直接绕过缓存的 f5c8b43a 替代。新程序同为 GCC 调试构建。负载、统计方法和指标含义见[缓存与路由复测](gateway-cache-benchmark.md)。

## 全量 V 测试及复查

`VJOBS=4 VFLAGS="-gc none" make test-all WITH_DB=1` 首轮 434 个文件中 431 个通过，3 个失败。以下复查保留了原断言和超时条件。所有文件均有通过记录，首轮全量命令仍以失败退出。

- `worker_http_memory_test.v` 明确要求启用 GC。`ws/handshake_memory_test.v` 在禁用回收时报告 TLS 握手内存未回收。按正式运行包的 GC 设置，使用 `VJOBS=1 VFLAGS="-gc boehm" VPHP_V_GC=boehm make test-fast` 指定内存测试文件，8/8 通过，包含两项首轮失败。无 GC 模式下的内存增长仍存在，仓库禁止在正式运行包上使用该模式。
- `inproc_vjsx_warmup_test.v` 等待重载任务写出标记超时。用相同 V 参数将该测试单独编译为可执行文件。并行编译其他用例时，单独运行也出现了 4 次超时。记录到原任务在释放后已写出完成标记。全量编译和基准结束后，同一二进制连续 3 次退出码均为 0。现象与负载相关，未证明调度器在高负载下稳定，未修改调度逻辑。

提交前逐文件比对 Linux 测试快照与挂载目录中变更的源码、补丁、测试和基准脚本，内容一致。

## 路由扫描

每个基线分别交替跑 7 轮，覆盖 10、16、100、128 和 1000 条规则，首条、末条和未命中共 15 种情况。Host 精确匹配，路径采用前缀匹配。表中给出各场景中位数的相对变化范围。P99 为每批平均耗时的分位数。

| 基线与数据 | 吞吐提高 | P99 降低 | 同时改善 |
|---|---:|---:|---:|
| [加入来源匹配前 2252129b](../bench/results/gateway-linux-routes-phase1.txt) | 206.0% 至 347.3% | 81.1% 至 96.5% | 15/15 |
| [加入来源匹配后 f5c8b43a](../bench/results/gateway-linux-routes.txt) | 115.5% 至 198.9% | 79.9% 至 95.0% | 15/15 |

另以 f5c8b43a 为 A，当前版本为 B，进行 16 组 ABBA 对照。[原始样本](../bench/results/gateway-linux-paired.txt)可用 [统计脚本](../bench/gateway_match_pairs.py)复算[配对结果](../bench/results/gateway-linux-stats.txt)。64 次进程启动测得的规则大小均为 1528 字节。

| 场景 | 配对吞吐变化 | 配对 P99 变化 | 吞吐与 P99 各自改善组数 |
|---|---:|---:|---:|
| 10 条首条 | +103.61% | -66.67% | 16/16 |
| 128 条首条 | +103.83% | -66.07% | 16/16 |
| 1000 条未命中 | +118.98% | -56.00% | 16/16 |

## 公开页面的回环缓存基准

[原始结果](../bench/results/gateway-linux-cache.txt)来自 6 轮轮换试验。每轮 100 个来源各请求同一个页面 4 次。

| 策略 | 命中率 | 回源 | 请求/秒 | P99 µs |
|---|---:|---:|---:|---:|
| 原隐式按 IP | 75% | 100 | 4764.71 | 472.02 |
| 默认按路由 | 99.75% | 1 | 6995.36 | 219.52 |
| 显式按 IP | 75% | 100 | 5207.10 | 400.44 |

默认策略减少 99 次回源，吞吐提高 46.8%，P99 降低 53.5%。显式按 IP 分区保持原回源次数。这些结果覆盖普通规则扫描和单连接共享内容，虚拟机调度会影响绝对耗时。全量扫描和专项复测的基线尾延迟差异明显，应在各自试验内比较，不能由此推断生产流量的加速倍数或所有地域查询的延迟。
