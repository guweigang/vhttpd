"""Each worker runs one isolated proxy at a time. Alternate assignment across pairs."""

import multiprocessing as mp
import sys

import measure


def once(name):
    measure.run(name, 1, 1, False)


if __name__ == "__main__":
    with mp.Pool(4) as pool:
        for i in range(int(sys.argv[1])):
            pool.map(
                once,
                ["relay", "mihomo", "mihomo", "relay"][i % 2 :] + ["relay"] * (i % 2),
            )
