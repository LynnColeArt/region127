"""Compare paired Go and Zig build targets using the regular loopback driver."""
import argparse
import csv
import os
from pathlib import Path
from statistics import median

from run import HEADER, run, server_order
from summary import CASES, read

BUILDS = ("zig-host", "go-v1", "zig-v2", "go-v2")
LABELS = ("Zig host", "Go v1", "Zig v2", "Go v2")
CONTRASTS = [(0, 1), (2, 3), (2, 0), (3, 1)]


def measure(args):
    directory = args.bin_dir.resolve()
    args.driver = directory / "load"
    sizes = {}
    for name in BUILDS:
        path = directory / name
        if name.startswith("zig"):
            path = path / "bin/flocizig"
        setattr(args, name.replace("-", "_"), path)
        sizes[name] = path.stat().st_size
    with args.csv.open("x") as handle:
        out = csv.writer(handle, lineterminator="\n")
        out.writerow(HEADER)
        for trial in range(args.rounds):
            for name in server_order(BUILDS, trial):
                run(args, name, trial + 1, sizes[name], out)
                handle.flush()


def report(rows, rounds):
    processes = {(r["server"], r["round"]): r for r in rows}
    trials = [str(i + 1) for i in range(rounds)]
    by_case = {(r["server"], r["op"], r["clients"], r["round"]): r for r in rows}

    def series(build, case, field="ops_s"):
        return [float(by_case[BUILDS[build], *case, t][field]) for t in trials]

    def pairs(case, i, j):
        a, b = series(i, case), series(j, case)
        return median(a) / median(b), [x/y for x, y in zip(a, b, strict=True)]

    print(f"Across {rounds} rounds, the driver validated {sum(int(r['operations']) for r in rows):,} "
          f"operations and {sum(int(r['requests']) for r in rows):,} timed requests.\n")
    print("| Target | Bytes | Startup | Peak RSS | Host busy range |")
    print("| --- | ---: | ---: | ---: | ---: |")
    for build, label in zip(BUILDS, LABELS, strict=True):
        proc = [processes[build, t] for t in trials]
        busy = [float(p["host_busy_pct"]) for p in proc]
        startup = median(float(p["startup_ms"]) for p in proc)
        peak = median(int(p["peak_rss_kib"]) for p in proc)/1024
        print(f"| {label} | {int(proc[0]['bytes']):,} | {startup:.2f} ms | {peak:.2f} MiB | "
              f"{min(busy):.2f}–{max(busy):.2f}% |")
    print("\n| Throughput comparison | Higher median | Led all rounds | Faster paired runs | "
          "Lower p95 | Range of ratios |")
    print("| --- | ---: | ---: | ---: | ---: | ---: |")
    for i, j in CONTRASTS:
        ratios, splits = zip(*(pairs(case, i, j) for case in CASES))
        lower = sum(median(series(i, c, "p95_us")) < median(series(j, c, "p95_us")) for c in CASES)
        wins = sum(r > 1 for r in ratios)
        all_rounds = sum(min(p) > 1 for p in splits)
        paired = sum(x > 1 for p in splits for x in p)
        n = len(CASES)
        print(f"| {LABELS[i]} / {LABELS[j]} | {wins}/{n} | {all_rounds}/{n} | {paired}/{n*rounds} | "
              f"{lower}/{n} | {min(ratios):.2f}–{max(ratios):.2f}× |")
    print("\nThroughput is in operations per second. Each build column shows a median. "
          "The ratios use unrounded values. Wins count individual rounds in which Zig v2 beat Go v2.\n")
    print("| Operation | Clients | Zig host | Go v1 | Zig v2 | Go v2 | Host / v1 | v2 / v2 | Wins |")
    print("| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |")
    for case in CASES:
        rates = [f"{median(series(i,case)):,.0f}" for i in range(len(BUILDS))]
        host, _ = pairs(case, 0, 1)
        v2, paired = pairs(case, 2, 3)
        print("| " + " | ".join([*case, *rates, f"{host:.2f}×", f"{v2:.2f}×",
                                f"{sum(x>1 for x in paired)}/{rounds}"]) + " |")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("csv", type=Path)
    parser.add_argument("--bin-dir", type=Path, help="run a new series in addition to reporting results")
    parser.add_argument("--rounds", type=int, default=os.getenv("ROUNDS", "8"))
    parser.add_argument("--count", type=int, default=os.getenv("COUNT", "12000"))
    args = parser.parse_args()
    if args.rounds < 1 or args.count < 8 or args.count % 8:
        parser.error("ROUNDS must be positive and COUNT must be a positive multiple of 8")
    if args.bin_dir is not None:
        measure(args)
    report(read(args.csv, args.rounds, required=BUILDS), args.rounds)


if __name__ == "__main__":
    main()
