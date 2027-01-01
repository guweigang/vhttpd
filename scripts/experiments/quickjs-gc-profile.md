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
