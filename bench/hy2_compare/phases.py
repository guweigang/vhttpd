"""Cold diagnostic. Keep separate from the uninstrumented benchmark samples."""
import http.client
import json
import sys
import threading

import measure


class TimedHTTPS(http.client.HTTPSConnection):
    def _tunnel(self):
        super()._tunnel()
        self.marks.append(measure.clock())

    def connect(self):
        super().connect()
        self.marks.append(measure.clock())


def sample(name):
    proxy = measure.launch(name)
    try:
        TimedHTTPS.marks = [measure.clock()]
        row = measure.request(proxy, threading.Barrier(1), TimedHTTPS)
        marks = TimedHTTPS.marks
        marks.append(marks[0] + row[0] / 1000)
        durations = [round(1000 * (b - a), 2) for a, b in zip(marks, marks[1:])]
        print(json.dumps([name, row[2], durations]), flush=True)
    finally:
        proxy.kill()
        proxy.wait()


if __name__ == "__main__":
    for i in range(int(sys.argv[1])):
        for name in ("relay", "mihomo")[:: 1 if i % 2 == 0 else -1]:
            sample(name)
