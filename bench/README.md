# k6 Benchmarks

For paired worker and runtime comparisons in CI, see the
[performance regression suite](regression/README.md).

## Variable convention

Primary variables now use `VHTTPD_*` prefix. Legacy names are still accepted for compatibility.

- `VHTTPD_BASE_URL` (legacy: `BASE_URL`)
- `VHTTPD_BENCH_PATH` (legacy: `PATH_UNDER_TEST`)
- `VHTTPD_STREAM_PATH` (legacy: `STREAM_PATH`)
- `VHTTPD_STREAM_MODE` (legacy: `STREAM_MODE`)
- `VHTTPD_WORKER_POOL_SIZE` (legacy: `POOL_SIZE`)
- `VHTTPD_BENCH_RUN_K6` (legacy: `RUN_K6`)
- `VHTTPD_APP_BOOTSTRAP` (legacy in script: `APP_BOOTSTRAP`)
- `VHTTPD_HOST`, `VHTTPD_PORT` (legacy: `HOST`, `PORT`)

## Prerequisite

Install k6:

```bash
brew install k6
```

## 0) One-command host regression

This script runs an end-to-end host check:

- build `vhttpd`
- start `vhttpd` with managed worker pool (`POOL_SIZE`, default `4`)
- run short + stream k6 benchmarks
- send `SIGINT` to `vhttpd`
- verify no `php/package/bin/php-worker` process is left for this run

Run:

```bash
bash /Users/guweigang/Source/vhttpd/bench/run_host_regression.sh
```

Tune:

```bash
PORT=19882 POOL_SIZE=6 bash /Users/guweigang/Source/vhttpd/bench/run_host_regression.sh
```

Skip k6 and only verify lifecycle:

```bash
RUN_K6=0 bash /Users/guweigang/Source/vhttpd/bench/run_host_regression.sh
```

Using unified names:

```bash
VHTTPD_PORT=19882 VHTTPD_WORKER_POOL_SIZE=6 bash /Users/guweigang/Source/vhttpd/bench/run_host_regression.sh
VHTTPD_BENCH_RUN_K6=0 bash /Users/guweigang/Source/vhttpd/bench/run_host_regression.sh
```

## 1) Short request benchmark

Default target:

- `VHTTPD_BASE_URL=http://127.0.0.1:19881`
- `VHTTPD_BENCH_PATH=/laravel/hello/guweigang`

Run:

```bash
k6 run /Users/guweigang/Source/vhttpd/bench/k6_short.js
```

Custom path:

```bash
VHTTPD_BASE_URL=http://127.0.0.1:19881 VHTTPD_BENCH_PATH=/health \
k6 run /Users/guweigang/Source/vhttpd/bench/k6_short.js
```

## 2) Stream benchmark (SSE/text)

Before running stream benchmark, start `vhttpd` with deterministic benchmark app:

```bash
cd /Users/guweigang/Source/vphpx/vslim
VHTTPD_APP=/Users/guweigang/Source/vhttpd/examples/stream-bench-app.php make serve
```

SSE default:

```bash
VHTTPD_BASE_URL=http://127.0.0.1:19881 VHTTPD_STREAM_MODE=sse VHTTPD_STREAM_PATH='/bench/stream?mode=sse&tokens=80&interval_ms=5&chunk_size=24' \
k6 run /Users/guweigang/Source/vhttpd/bench/k6_stream.js
```

Text stream:

```bash
VHTTPD_BASE_URL=http://127.0.0.1:19881 VHTTPD_STREAM_MODE=text VHTTPD_STREAM_PATH='/bench/stream?mode=text&tokens=80&interval_ms=5&chunk_size=24' \
k6 run /Users/guweigang/Source/vhttpd/bench/k6_stream.js
```

## Recommended comparison matrix

Use these two groups for reproducible stream transport benchmarks.

### Group A: transport overhead (fixed tokens, vary interval)

SSE:

```bash
for i in 0 1 5; do
  echo "=== SSE interval_ms=$i ==="
  VHTTPD_BASE_URL=http://127.0.0.1:19881 VHTTPD_STREAM_MODE=sse \
  VHTTPD_STREAM_PATH="/bench/stream?mode=sse&tokens=80&interval_ms=$i&chunk_size=24" \
  k6 run /Users/guweigang/Source/vhttpd/bench/k6_stream.js
done
```

Text:

```bash
for i in 0 1 5; do
  echo "=== TEXT interval_ms=$i ==="
  VHTTPD_BASE_URL=http://127.0.0.1:19881 VHTTPD_STREAM_MODE=text \
  VHTTPD_STREAM_PATH="/bench/stream?mode=text&tokens=80&interval_ms=$i&chunk_size=24" \
  k6 run /Users/guweigang/Source/vhttpd/bench/k6_stream.js
done
```

### Group B: scalability (fixed interval, vary tokens)

SSE:

```bash
for t in 40 80 160; do
  echo "=== SSE tokens=$t ==="
  VHTTPD_BASE_URL=http://127.0.0.1:19881 VHTTPD_STREAM_MODE=sse \
  VHTTPD_STREAM_PATH="/bench/stream?mode=sse&tokens=$t&interval_ms=5&chunk_size=24" \
  k6 run /Users/guweigang/Source/vhttpd/bench/k6_stream.js
done
```

Text:

```bash
for t in 40 80 160; do
  echo "=== TEXT tokens=$t ==="
  VHTTPD_BASE_URL=http://127.0.0.1:19881 VHTTPD_STREAM_MODE=text \
  VHTTPD_STREAM_PATH="/bench/stream?mode=text&tokens=$t&interval_ms=5&chunk_size=24" \
  k6 run /Users/guweigang/Source/vhttpd/bench/k6_stream.js
done
```

Tip:

- Group A helps isolate runtime/transport overhead.
- Group B helps verify near-linear growth with stream length.

## Worker scheduler microbenchmark

Run `make bench-worker-scheduler` to measure one idle socket reservation and
release in nanoseconds. Each case prints four rounds of 5,000 iterations.
Discard the warm-up round and compare the median of the other three on the
same host and compiler. Pools have 4, 32 or 128 slots. With `one_idle=true`,
all slots except the last remain busy throughout the run.

The fixture uses synthetic slots without native processes. It exercises
selection and completion accounting only. Use the k6 scenarios above for
HTTP throughput, process interaction and end-to-end latency.

## Local proxy soak test

Build the server, then run the self-contained driver on macOS or Linux.
It creates temporary loopback listeners, a temporary configuration and its
own origin. macOS uses `ps` and `lsof`. Linux uses `ps` and `/proc`.

```sh
python3 bench/proxy_soak.py --binary ./vhttpd --seconds 60 --interval 10
python3 bench/proxy_soak.py --seconds 86400 --interval 60 --clients 4 --rate 100 > soak.ndjson
```

The rate is an aggregate ceiling. Each client waits for its response before
issuing a fresh connection. Each load sample includes interval P99 in ms,
cumulative request and failure counts, RSS in KiB, open descriptors and
threads for the server process. `origin_tcp` counts live connections at the
local origin, including pooled keep-alives. Compare warm samples with idle
readings after one second and after `--cooldown` seconds (default 35, past
the 30-second idle GC quiet period). The script exits with an error on failed
requests or forced shutdown. Allow space for temporary server event logs on
long runs. The driver removes the temporary directory on exit.

The test sets `VHTTPD_PROXY_BUFFER_MIB=1` for the child only. It checks
repeated HTTP 503 responses for buffered 1.5 MiB error bodies, complete
stream delivery at the same size and recovery on small requests. It also
holds one 768 KiB upstream error response open while requesting another,
then verifies capacity returns after the first completes. Normal
instances default to 256 MiB shared across their listeners. This budget
tracks buffered proxy payloads through rendering. It excludes streaming,
headers, allocator overhead, cached responses and downstream socket queues.

## Mixed resident service soak on macOS and Linux

Use Node.js 22.4+ with global WebSocket support, PHP with PDO SQLite, the
installed PHP worker package, and `pgrep`. macOS uses `ps` and `lsof`.
Linux needs access to the server and worker entries under `/proc`.
The argument is the duration in seconds (default 120). Start from the repo root.

```sh
mkdir -p tmp
VHTTPD_BIN=./vhttpd node bench/resident_soak.mjs 7200 >tmp/resident-soak.jsonl
```

The fixture binds ephemeral loopback ports. Each round overlaps one HTTP
request to an async JS handler, one PHP Worker request that updates and reads
an in-memory SQLite counter, and one checked WebSocket echo. The primary
engine serves WebSocket upgrades. The client pauses 50 ms between rounds and
reconnects every 256 echoes. This measures steady state and connection churn.
Use a separate throughput benchmark for saturation.

The first JSON line identifies the server PID. Every 30 seconds the client
reports cumulative operation counts, server and worker RSS in KiB, file
descriptors, threads, established TCP connections, and each lane's last
sampled QuickJS heap in bytes and explicit GC count. The first sample at
or after 60 seconds sets the resource baseline. Each process has a growth
allowance of 128 MiB RSS, 32 descriptors and 16 threads. Unexpected worker
replacement, lane failures or rebuilds, mismatched replies, and resource
limit breaches fail the run. These limits catch large regressions. Compare
the full sample series across repeated runs to investigate smaller trends.

A successful run ends with `"phase":"passed"` after shutdown and worker
cleanup. SIGINT or SIGTERM to the Node driver requests an orderly early
stop and produces `"phase":"stopped"`. An incomplete series is not a pass.

## Sampled HTTP diagnostics

See [HTTP profiling](diagnostics/README.md) for the opt-in stage timer, CSV
summary and matched workload generator. The [Muse](diagnostics/muse.md) and
[Cue](diagnostics/cue.md) briefs use the uninstrumented v0.9.7 release as
their external baseline.

## Network matching regression

Run `bash bench/network_match.sh` from a checkout with history, V and clang.
The baseline defaults to the design-only commit `0d3a7d41`. An optional argument
selects another revision that still has the original private HTTP list helper.
The script extracts that helper and the egress module into a temporary directory
and builds both versions with the same candidate harness and `-prod` settings.

Each row compares first hit (0), last hit (1) or miss (2) for 10, 100 and 1000
entries. `host` measures the HTTP authority predicate. `suffix` measures ordered
suffix decisions, and `mixed` interleaves exact names with one IPv4 CIDR per
ten rules. These are prebuilt lists, independent of configuration text limits.
Each binary records 121 batches per case. The table shows the median across
seven alternating runs of each batch percentile, in nanoseconds per lookup.
These are batch averages, not individual HTTP request latencies. No listener,
URL parsing, route cache, DNS or proxy transport is included. Use the
[regression suite](regression/README.md) for the separate VJSX dispatch check.

See [HY2 and policy comparison](hy2_compare/README.md) for the isolated
vhttpd/Mihomo workloads and offline report generator.
