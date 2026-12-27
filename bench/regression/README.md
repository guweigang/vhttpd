# vhttpd regression suite

Each round exercises 30,000 worker leases/releases with 128 idle slots,
30,000 with only the last slot free, and 1,000 HTTP dispatches through
the in-process VJSX executor using one runtime thread and a fixed response.
The worker fixture uses in-memory slot records. Dispatch validates both
status and body. The suite requires no listening service or database.

Prepare native libraries and the toolchain from scripts/ci/toolchain.env
as in .github/actions/setup-runtime. VJSX_DIR and VJS_QUICKJS_PATH default
to .deps/vjsx and .deps/quickjs. Both must be git checkouts containing
the pinned revisions. The runner applies the SDK QuickJS patch to a
temporary source snapshot. Make VJSX implementation changes in its own
repository and update its pin separately.

## Run from the repository root

Use Python 3.10+, git, tar, cc and the pinned V checkout on PATH. The V
binary must report the pinned revision and its tracked vlib and cmd/v
must be clean. The runner uses temporary dependency snapshots, clears
VFLAGS and records revisions, flags, compiler and harness digest.

```sh
python3 -B -m unittest discover -s bench/regression
python3 -B bench/regression/run.py --base HEAD --rounds 5 --out /tmp/performance.json
```

HEAD compares committed source with your working tree. For committed changes
use HEAD^ or another compatible revision. Omit --base for a standalone sample.
The same candidate harness and dependency versions build both sides with
-prod, -nocache and bundled Boehm. A change to a dependency pin is therefore
not isolated by this comparison. Do not compare different harnesses or hosts.

Each case starts a fresh process per round and revision. Order alternates.
A 10% warm-up precedes timed operations including result checks. Percentiles
use nearest rank. Compare medians of per-round measurements, never a pooled
percentile. CPU is process CPU per operation. Peak RSS includes setup.
GC counts and times cover the interval between Boehm post-stop and pre-restart
events during measurement. They exclude the time to stop and resume threads.

## CI

Pull requests compare against their target SHA, mainline pushes against
the previous tip, manual runs against HEAD^. Five rounds on one Ubuntu
runner produce a job summary and a 30-day JSON artifact including individual
rounds. A correctness, build or measurement error fails the job.

Warnings fire for P95 or CPU/op increases over 25%, P99 over 35%, peak RSS
over both 25% and 2 MiB, cumulative GC time over both 50% and 1 ms, or
throughput loss over 20%. Reproduce alerts on an idle host. Select strict
on manual dispatch or add --strict to a local comparison for exit code 2
after the report is saved. Comparisons require at least three rounds.
