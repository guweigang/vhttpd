"""Summarize anonymous soak samples by the nearest host load observation."""
import bisect
import collections
import json
import math
import pathlib
import sys


def summarize(folder, cores):
    def rows(file):
        return [json.loads(line) for line in (folder / file).read_text().splitlines() if line.endswith('}')]

    samples = rows('samples.jsonl')
    metrics = rows('metrics.jsonl')
    timestamps = [m['at'] for m in metrics]
    start = next(s['at'] for s in samples if s['op'] == 'start')
    result = {'cores': cores, 'buckets': {}, 'swap_windows': []}
    durations = collections.defaultdict(list)
    for prev, current in zip(metrics, metrics[1:]):
        if 'Swapouts' in current.get('vm_pages', {}) and 'Swapouts' in prev.get('vm_pages', {}):
            delta = current['vm_pages']['Swapouts'] - prev['vm_pages']['Swapouts']
            if delta > 0:
                result['swap_windows'].append([(prev['at']-start)//1000, (current['at']-start)//1000, delta])
    for sample in samples:
        op = sample['op']
        if op in ('identity','business'):
            op = 'foreground'
        if op not in ('foreground','file','isolation','capacity','burst','cron'):
            continue
        idx = bisect.bisect_left(timestamps, sample['at'])
        metric = min(metrics[max(0,idx-1):idx+1],key=lambda m:abs(m['at']-sample['at']))
        tag = 'high' if metric.get('load1',0) >= cores else 'normal'
        if abs(metric['at']-sample['at']) > 15000 or 'load1' not in metric:
            tag = 'unobserved'
        group = result['buckets'].setdefault(tag,{})
        tally = group.setdefault(op,{'ok':0,'total':0})
        tally['total'] += 1
        if 'error' not in sample:
            tally['ok'] += 1
            durations[tag,op].append(sample['ms'])
    for (tag,op),values in durations.items():
        result['buckets'][tag][op]['success_p95_ms'] = sorted(values)[math.ceil(.95*len(values))-1]
    result['max_load1'] = max(m.get('load1',0) for m in metrics)
    result['journal_last'] = metrics[-1].get('journals')
    result['journal_peak'] = max(m.get('journals',0) for m in metrics)
    return result


if __name__=='__main__':
    print(json.dumps(summarize(pathlib.Path(sys.argv[1]),int(sys.argv[2])),indent=2))
