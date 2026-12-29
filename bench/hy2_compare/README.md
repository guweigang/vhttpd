# HY2 and routing comparison

This is an opt-in benchmark for infrastructure you control. It adds no dependencies
to vhttpd. See [the report](../../docs/hy2-benchmark.md) for scope and caveats.
Recompute the tables without network access or secrets from the repository root.

```sh
python3 bench/hy2_compare/report.py bench/hy2_compare/samples
```

## Policy

Use a trusted checkout of MetaCubeX/mihomo at v1.19.36. Install V and Go on
PATH. The script builds only three unmodified rule files and RuleHost, with
minimal metadata and interface definitions. No DNS, config parser, outbound
adapter, provider, or full Mihomo build is involved.

```sh
bash bench/hy2_compare/policy.sh /path/to/mihomo >policy.txt
```

Rows contain implementation, mode, rule count, first/last/miss (0/1/2),
median and P99 batch-average ns per decision. Each executable runs three times.
V cache rows also include URL parsing and locking.

## Network

Use a private temporary directory per machine. Keep credentials out of the
repository and CLI arguments. Disable core dumps. Run only with permission
on both machines. The test expects HY2 to allow a TCP connection to the
server's own loopback address. If disallowed, skip this fixture.

1. On the HY2 host with **unused loopback TCP 443**, prepare a short-lived
   test certificate. Run the fixture under a time limit. It binds loopback
   only, drops privileges before TLS processing when started via sudo, and
   returns a fixed response. Keep the private key on this host.

```sh
umask 077
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=localhost \
  -addext subjectAltName=IP:127.0.0.1 -keyout key.pem -out cert.pem
sudo timeout 1800 /usr/bin/python3 -I -B origin.py
```

2. Build the V adapter from the repository root on Linux with matching ABI.
   Put it, the verified Linux Mihomo executable named `mihomo`, the public
   `cert.pem`, and the Python scripts in the private client directory.

```sh
v -prod -cc clang -d use_openssl -d use_bundled_libgc -gc boehm -enable-globals \
  -path "$PWD/src|@vlib|@vmodules" -o /path/to/relay bench/hy2_compare/relay.v
```

3. Set BENCH_SERVER (host:port), BENCH_SNI and BENCH_PASSWORD_FILE (path to
   existing protected secret) in the Linux client environment. The following
   commands require Python 3.10+ and Linux /proc. Use distinct output files.
   Cold and warm started about five seconds apart. The paired diagnostic
   started during the third warm round. Timing and route conditions vary.

```sh
umask 077
ulimit -c 0
export GOMAXPROCS=2 GC_MARKERS=1
timeout 1200 python3 cold.py 54 >cold.jsonl
timeout 1200 python3 warm.py 7 16 1 8 4 >warm.jsonl
timeout 600 python3 reuse.py 128 >pairs.ndjson
```

Each JSONL line represents one proxy lifetime. Rows contain completion ms,
response header ms (null on failure), and truncated SHA-256 or exception type.
Ready is ms, CPU and elapsed are seconds, RSS is peak KiB. UDP counts are
sampled only for warm runs. Paired rows contain implementation, sequence,
socket continuity and the same response tuple. Stop the fixture after testing,
verify loopback TCP 443 is released, and delete temporary client/server files.

For the second run with single-parse IPv4 and multiplexing, use the same scripts
against the adjacent dataset. Keep the first run intact for comparison.

```sh
python3 bench/hy2_compare/report.py bench/hy2_compare/mux_samples
```

See [the follow-up report](../../docs/hy2-multiplex-benchmark.md) for the
before/after comparison and the distinction between UDP socket continuity and
QUIC streams.

## Event loop run

The network-only dataset is in `loop_samples`. The first iteration used a
10 ms admission ceiling and a single flush per turn. Its complete data is
retained in `loop_samples/pilot`. Both datasets use the same three workloads
above and add separate diagnostics.

- `python3 phases.py 16 >phases.ndjson` alternates independent cold starts.
  Each row records the adapter, response digest or exception class, and a list
  of durations in ms for CONNECT, target TLS, and HTTP through body validation.
  A failed stage ends the list. CONNECT can be acknowledged at different
  protocol stages by the two implementations.
- `python3 paired.py >paired.ndjson` runs two V binaries named `before/relay`
  and `after/relay` in parallel on the same client host. Use the same protected
  environment with absolute secret paths. Seven rounds alternate worker order.
  Each side runs 16 requests per round at concurrency 8 then 4. Run after the
  main warm and reuse tests. These rows are reported separately.
- `python3 report.py loop_samples` and `python3 report.py loop_samples/pilot`
  recompute the tables and diagnostics. No credentials or network are required
  for the reports.

See the [event loop results](../../docs/hy2-event-loop.md).
