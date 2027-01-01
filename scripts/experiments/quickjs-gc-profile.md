# QuickJS 自动回收计时

仅用于隔离的 POSIX 压测环境。在 vhttpd 仓库准备好 QuickJS-NG 和 VJSX 后执行以下命令。脚本读取当前依赖并生成独立源码目录，遇到未知的插桩位置会失败。不要将测试二进制用于托管服务。

```sh
stage=$(mktemp -d)
python3 scripts/experiments/quickjs_gc_profile.py .deps/quickjs "$stage/qjs"
cc -std=gnu11 -I"$stage/qjs" scripts/experiments/quickjs_gc_profile_test.c \
  "$stage/qjs/quickjs.c" "$stage/qjs/dtoa.c" "$stage/qjs/libregexp.c" \
  "$stage/qjs/libunicode.c" -lm -o "$stage/gc-test"
"$stage/gc-test"
make prod WITH_PASSKEYS=1 WITH_VAULT=1 V_PROD_FLAGS='-d pg_profile' \
  VJS_QUICKJS_PATH="$stage/qjs" BUILD_STAGE_ROOT="$stage/src" VHTTPD_BIN="$stage/vhttpd"
export VHTTPD_BIN="$stage/vhttpd"
```

在 JS 中读取 `globalThis.__vhttpdAutoGC()` 获取当前运行时累计自动回收纳秒数，传任意一个参数获取次数。读取返回数字，不在 GC 路径分配 JS 对象或写日志。每个运行时独立计数，共享运行时的上下文共享计数。应在同一运行时内取差值，异步等待期间其他任务的回收可能计入。测试构建暴露了高精度计时能力，普通构建不安装此函数。

计时器在 `js_trigger_gc` 中用 `CLOCK_MONOTONIC` 包围 `JS_RunGC`。墙钟时间包含回收过程中发生的线程调度等待，纳秒是记录单位。手动维护、运行时销毁、引用计数释放、V 宿主的 Boehm GC 以及 PollyDB 进程的 GC 不属于该计数。自动回收时间已包含在对应阶段墙钟时间内。

## 同时采集宿主时间

在 Darwin 或 Linux 上使用 Boehm GC 构建，给上面的 V_PROD_FLAGS 再加 `-d vjsx_host_profile`。仅用于隔离压测，构建后应用运行时可直接调用 `globalThis.__vhttpdHostSample()`。返回数组依次是单调时钟纳秒、当前线程 CPU 纳秒、进程内线程标识、宿主累计全局暂停纳秒、累计暂停次数和当前线程的 HTTP QoS 临时申请深度。线程标识独立生成，未暴露原始线程地址。普通构建没有该 JS 接口。

探针在创建第一个应用运行时时接入 Boehm 事件，并继续调用原来的观察器。全局暂停从所有线程停下计至开始恢复。每个区间在完成时计入进程累计值，其他线程触发的 GC 也可能计入。它与 QuickJS 自动回收及独立 PollyDB 进程的暂停分开统计。墙钟时间与各项等待、暂停可能重叠。

仅在同一线程的同步代码段上计算两次线程 CPU 时间差。墙钟减 CPU 包含调度、锁和其他等待。异步数据库调用跨越的区间不用于推算调度延迟。macOS 上可设置 VHTTPD_VJSX_HTTP_QOS=user_initiated 测试前台临时调度优先级。申请深度大于零说明成功获取系统令牌，无法据此推断实际获得的 CPU 时间。
