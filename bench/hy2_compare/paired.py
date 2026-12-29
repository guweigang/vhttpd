"""Additional same-host A/B for two V adapters, separate from Mihomo runs."""
import contextlib
import io
import json
import multiprocessing as mp
import os
from pathlib import Path

import measure


def batch(path, width):
    before = Path.cwd()
    data = io.StringIO()
    try:
        os.chdir(path)
        with contextlib.redirect_stdout(data):
            measure.run("relay", width, 16 // width, True)
    finally:
        os.chdir(before)
    row = json.loads(data.getvalue())
    row["name"] = path
    return row


if __name__ == "__main__":
    with mp.Pool(2) as pool:
        for i in range(7):
            for width in (8, 4):
                order = ("before", "after")[:: 1 if i % 2 == 0 else -1]
                for row in pool.starmap(batch, [(d, width) for d in order]):
                    print(json.dumps(row), flush=True)
