"""Read anonymized JSON lines and policy samples, emit Markdown tables."""

import collections
import json
import math
import statistics
import sys
from pathlib import Path


def pct(xs, q):
    return sorted(xs)[math.ceil(q * len(xs) / 100) - 1]


def network(files):
    cases = collections.defaultdict(list)
    for f in files:
        for line in f.read_text().splitlines():
            a = json.loads(line)
            cases[(a["width"] if a["warm"] else 0, a["name"])].append(a)
    print(
        "| 并发 | 实现 | 成功/请求 | 就绪 P50/P99 ms | 响应头 P50 ms | 完成 P50/P95/P99 ms | 成功 req/s | CPU ms/成功 | 单核 % | RSS 峰值 MiB | UDP 总数/峰值 |"
    )
    print("|---|---|---|---|---|---|---|---|---|---|---|")
    for (width, name), runs in sorted(cases.items()):
        rows = [r for a in runs for r in a["rows"]]
        ok = [r for r in rows if r[1] is not None]
        if not ok:
            raise ValueError("no successful requests")
        assert all(r[2] == "14c55d700c4d73c2" for r in ok)

        def percs(data, points):
            return "/".join(str(round(pct(data, q))) for q in points)

        ready = percs([a["ready"] for a in runs], [50, 99]) if not width else "—"
        delay = percs([r[0] for r in ok], [50, 95, 99])
        header = percs([r[1] for r in ok], [50])
        sec = sum(a["elapsed"] for a in runs)
        cpu = sum(a["cpu"] for a in runs)
        rss = max(a["rss"] for a in runs) / 1024
        rate = f"{len(ok) / sec:.2f}" if width else "—"
        util = f"{100 * cpu / sec:.2f}" if width else "—"
        udp = (
            f"{sum(a['udp'] for a in runs)}/{max(a['peak'] for a in runs)}"
            if width
            else "—"
        )
        print(
            f"| {width or '冷'} | {name} | {len(ok)}/{len(rows)} | {ready} | {header} | {delay} | {rate} | {cpu * 1000 / len(ok):.2f} | {util} | {rss:.1f} | {udp} |"
        )
        if not width:
            print(
                name,
                "startup+request excluding settle",
                percs(
                    [
                        a["ready"] + a["rows"][0][0]
                        for a in runs
                        if a["rows"][0][1] is not None
                    ],
                    [50, 95, 99],
                ),
                file=sys.stderr,
            )
        errors = collections.Counter(r[2] for r in rows if r[1] is None)
        if errors:
            print(width, name, errors, file=sys.stderr)
        if width:
            print(
                width,
                name,
                "warmup failures",
                sum(a["warmup"][1] is None for a in runs),
                file=sys.stderr,
            )


def policy(path):
    data = collections.defaultdict(list)
    for line in path.read_text().splitlines():
        lang, mode, n, pos, p50, p99 = line.split()
        data[mode, int(n), int(pos), lang].append((int(p50), int(p99)))

    def pair(key):
        xs = data[key]
        assert len(xs) == 3
        return "/".join(str(statistics.median(col)) for col in zip(*xs))

    print(
        "| 规则 | 数量 | 首 V | 首 Go | 末 V | 末 Go | 未命中 V | 未命中 Go | 热缓存 V |"
    )
    print("|---|---|---|---|---|---|---|---|---|")
    for mode in ["domain", "suffix", "mixed", "cidr"]:
        for n in [10, 100, 1000]:
            cells = [
                pair((mode, n, pos, lang)) for pos in range(3) for lang in ["v", "go"]
            ]
            cells.append(pair(("cache-" + mode, n, 1, "v")))
            print("|", mode, "|", n, "|", " | ".join(cells), "|")


def reuse(path):
    paired = collections.defaultdict(dict)
    kinds = collections.defaultdict(collections.Counter)
    for line in path.read_text().splitlines():
        name, idx, kind, row = json.loads(line)
        kinds[name][kind] += 1
        if row[1] is not None:
            assert row[2] == "14c55d700c4d73c2"
            paired[idx][name] = (kind, row[0])
    print(kinds, file=sys.stderr)
    for kind in ["same", "changed"]:
        both = [
            x
            for x in paired.values()
            if len(x) == 2 and x["relay"][0] == kind and x["mihomo"][0] == "same"
        ]
        if not both:
            continue
        print(kind, len(both), file=sys.stderr)
        for name in ["relay", "mihomo"]:
            times = [x[name][1] for x in both]
            print(name, [pct(times, q) for q in (50, 95, 99)], file=sys.stderr)


def phases(path):
    stages = collections.defaultdict(list)
    errors = collections.Counter()
    for line in path.read_text().splitlines():
        name, result, spans = json.loads(line)
        if result != "14c55d700c4d73c2":
            errors[name, result] += 1
        else:
            assert len(spans) == 3
            stages[name].append(spans)
    for name, spans in stages.items():
        medians = [round(statistics.median(xs)) for xs in zip(*spans)]
        print(name, len(spans), "median CONNECT/TLS/response ms", medians, file=sys.stderr)
    if errors:
        print(errors, file=sys.stderr)


if __name__ == "__main__":
    folder = Path(sys.argv[1])
    network(sorted(folder.glob("*.jsonl")))
    print()
    if (folder / "policy.txt").exists():
        policy(folder / "policy.txt")
    if (folder / "pairs.ndjson").exists():
        reuse(folder / "pairs.ndjson")
    if (folder / "paired.ndjson").exists():
        print()
        network([folder / "paired.ndjson"])
    if (folder / "phases.ndjson").exists():
        phases(folder / "phases.ndjson")
