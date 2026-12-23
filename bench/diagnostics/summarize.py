"""Summarize [http.profile] lines by listener, pipeline and status."""
import argparse
from collections import defaultdict
import csv
import json
import math
import sys


def summarize(source, target):
    groups = defaultdict(list)
    for number, line in enumerate(source, 1):
        if not line.startswith('[http.profile] '):
            continue
        try:
            row = json.loads(line[len('[http.profile] '):])
            key = row['listener'], row['pipeline'], row['status']
            sample = dict(row['stages_ns'], total=row['total_ns'])
            if not all(isinstance(t, int) and t >= 0 for t in sample.values()):
                raise ValueError('bad duration')
            groups[key].append(sample)
        except (ValueError, KeyError, TypeError) as exc:
            raise ValueError(f'invalid profile on line {number}') from exc
    if not groups:
        raise ValueError('no [http.profile] samples')
    writer = csv.writer(target)
    writer.writerow(['listener', 'pipeline', 'status', 'stage', 'requests', 'observed',
                     'p50_us', 'p95_us', 'p99_us', 'tail_observed', 'tail_mean_us'])
    for key, rows in sorted(groups.items()):
        rows.sort(key=lambda row: row['total'], reverse=True)
        tail = rows[:math.ceil(len(rows) / 100)]
        for stage in sorted({k for row in rows for k in row}):
            values = sorted(row[stage] for row in rows if stage in row)
            slow = [row[stage] for row in tail if stage in row]
            percentiles = [values[math.ceil(p * len(values) / 100) - 1] / 1000 for p in (50, 95, 99)]
            writer.writerow([*key, stage, len(rows), len(values), *percentiles, len(slow),
                             round(sum(slow) / len(slow) / 1000, 3) if slow else ''])


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('log', nargs='?', default='-')
    args = parser.parse_args()
    if args.log == '-':
        summarize(sys.stdin, sys.stdout)
    else:
        with open(args.log, encoding='utf-8', errors='replace') as log:
            summarize(log, sys.stdout)
