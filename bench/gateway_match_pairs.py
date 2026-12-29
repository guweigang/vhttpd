"""Summarize raw ABBA blocks from GATEWAY_PAIRED=1 bash bench/gateway_match.sh."""
from statistics import median
import sys

rows = [line.split() for line in sys.stdin if line.strip()]
print("rules blocks metric base candidate paired_pct wins base_repeat_abs_pct")
for count in (10, 128, 1000):
    samples = [r for r in rows if int(r[1]) == count]
    if not samples or len(samples) % 4:
        raise ValueError(f"incomplete series for {count}")
    blocks = [samples[i:i+4] for i in range(0, len(samples), 4)]
    for block in blocks:
        if [r[0] for r in block] != ["base", "new", "new", "base"]:
            raise ValueError("expected base/new/new/base")
        if any(int(r[2]) != (count if count == 1000 else 0) for r in block):
            raise ValueError("unexpected position")
    for col, metric in enumerate(("p50", "p95", "p99", "throughput"), 3):
        before, after, changes, noise = [], [], [], []
        for block in blocks:
            a, b, c, d = (int(r[col]) for r in block)
            before.extend((a, d))
            after.extend((b, c))
            changes.append(100 * ((b+c)/(a+d) - 1))
            noise.append(100 * abs(d/a - 1))
        wins = sum(x > 0 if metric == "throughput" else x < 0 for x in changes)
        print(count, len(blocks), metric, median(before), median(after),
              round(median(changes), 2), wins, round(median(noise), 2))
