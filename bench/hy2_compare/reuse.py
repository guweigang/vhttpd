"""Classify paired sequential requests using proxy UDP socket continuity."""

import concurrent.futures as cf
import json
import sys
import threading
import time

import measure


def sample(proxy, barrier):
    row = measure.request(proxy, barrier)
    return row, measure.udp(proxy)


def pairs(count):
    proxies = {}
    previous = {}
    try:
        for name in ("relay", "mihomo"):
            proxies[name] = measure.launch(name)
        with cf.ThreadPoolExecutor(max_workers=2) as pool:
            for i in range(count + 1):
                b = threading.Barrier(2)
                tasks = {name: pool.submit(sample, p, b) for name, p in proxies.items()}
                for name, f in tasks.items():
                    row, ids = f.result()
                    if i:
                        kind = "unknown"
                        if len(ids) == len(previous[name]) == 1:
                            kind = "same" if ids == previous[name] else "changed"
                        print(json.dumps([name, i, kind, row]), flush=True)
                    previous[name] = ids if row[1] is not None else set()
                time.sleep(0.05)
    finally:
        for p in proxies.values():
            p.kill()
            p.wait()


if __name__ == "__main__":
    pairs(int(sys.argv[1]))
