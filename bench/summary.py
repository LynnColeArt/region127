"""Validate the full trial matrix and print medians of per-trial statistics."""
import csv
import itertools
import math
import statistics
import sys
from pathlib import Path

SERVERS = ("zig", "go", "java")
COMMON = ("S3.GET-1KiB", "S3.PUT-1KiB", "S3.GET-64KiB", "DDB.GetItem-hot", "DDB.GetItem-128",
          "DDB.PutItem-128", "DDB.Query-8", "Events.Pattern", "Kinesis.Describe", "States.Describe",
          "Lambda.GetFunction", "SQS.Cycle")
VECTORS = "Vectors.Search-64"
CASES = list(itertools.product((*COMMON, VECTORS), ("1", "8")))
MEDIAN = statistics.median


def read(path, rounds):
    with path.open() as file:
        rows = list(csv.DictReader(file))
    expected = {(str(i), name, op, n)
                for i in range(1, rounds + 1) for name in SERVERS for op, n in CASES
                if op != VECTORS or name != "java"}
    actual = {(r["round"], r["server"], r["op"], r["clients"]) for r in rows}
    if not expected or actual != expected or len(rows) != len(expected) or len({r["operations"] for r in rows}) != 1:
        raise SystemExit("Incomplete, duplicated or inconsistent measurements")
    for r in rows:
        count = int(r["operations"])
        if count <= 0 or count % 8 or int(r["requests"]) != count * (3 if r["op"] == "SQS.Cycle" else 1):
            raise SystemExit("Incorrect operation or request count")
        if not 0 < float(r["p50_us"]) <= float(r["p95_us"]) <= float(r["p99_us"]) < math.inf:
            raise SystemExit("Invalid latency quantiles")
        if not 0 < float(r["ops_s"]) < math.inf or not 0 < float(r["startup_ms"]) < math.inf:
            raise SystemExit("Invalid throughput or startup time")
        if int(r["bytes"]) <= 0:
            raise SystemExit("Invalid artifact size")
        if r.get("host_busy_pct") and not 0 <= float(r["host_busy_pct"]) <= 100:
            raise SystemExit("Invalid CPU utilization")
        if r.get("peak_rss_kib") and int(r["peak_rss_kib"]) < max(int(r["initial_rss_kib"]), int(r["final_rss_kib"])):
            raise SystemExit("Resident high-water mark is below a reading")
    return rows


def main():
    path = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).with_name("results.csv")
    rounds = int(sys.argv[2]) if len(sys.argv) > 2 else 6
    rows = read(path, rounds)
    print(f"{sum(int(r['operations']) for r in rows):,} timed operations across "
          f"{sum(int(r['requests']) for r in rows):,} timed HTTP requests")
    for name in SERVERS:
        server = [r for r in rows if r["server"] == name]
        size, = {int(r["bytes"]) for r in server}
        print(f"{name} {size:,} bytes", end="")
        for field in ("startup_ms", "initial_rss_kib", "final_rss_kib", "peak_rss_kib", "host_busy_pct"):
            if field not in server[0]:
                continue
            values = []
            for i in range(1, rounds + 1):
                value, = {r[field] for r in server if r["round"] == str(i)}
                if value:
                    values.append(float(value))
            if len(values) == rounds:
                print(f"  {field} {MEDIAN(values):,.2f}", end="")
        print()
    print("| Operation | Clients | Zig | Go | Java | Zig / Go | Zig / Java |")
    print("|---|---:|---:|---:|---:|---:|---:|")
    ratios = {"go": [], "java": []}
    wins = {name: [] for name in ratios}
    for op, n in CASES:
        cells, rates = [], {}
        for name in SERVERS:
            group = [r for r in rows if (r["server"], r["op"], r["clients"]) == (name, op, n)]
            if not group:
                cells.append("—")
                continue
            rate, p50, p95 = [MEDIAN(float(row[key]) for row in group) for key in ("ops_s", "p50_us", "p95_us")]
            rates[name] = rate
            cells.append(f"{rate:,.0f} ({p50:.1f} / {p95:.1f})")
            trials = {row["round"]: float(row["ops_s"]) for row in group}
            if name == "zig":
                baseline = trials
            else:
                wins[name].append(sum(baseline[i] > v for i, v in trials.items()))
        for name in ratios:
            if name in rates:
                ratio = rates["zig"] / rates[name]
                ratios[name].append(ratio)
                cells.append(f"{ratio:.2f}×")
            else:
                cells.append("—")
        print(f"| {op} | {n} | {' | '.join(cells)} |")
    for name, values in ratios.items():
        print(f"Zig led {name} in {sum(x > 1 for x in values)} of {len(values)} median throughput comparisons.")
        print(f"Zig led in all {rounds} rounds in {wins[name].count(rounds)} cases and "
              f"in zero rounds in {wins[name].count(0)} cases.")


if __name__ == "__main__":
    main()
