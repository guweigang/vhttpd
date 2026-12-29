import multiprocessing as mp
import sys

import measure


def series(name, width, count):
    measure.run(name, width, count // width, True)


if __name__ == "__main__":
    with mp.Pool(2) as pool:
        for i in range(int(sys.argv[1])):
            for width in map(int, sys.argv[3:]):
                pool.starmap(
                    series, [(n, width, int(sys.argv[2])) for n in ("relay", "mihomo")]
                )
