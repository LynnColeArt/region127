"""Validate the full trial matrix and print medians of per-trial statistics."""
import csv
import itertools
import math
import statistics
import sys
from decimal import Decimal, ROUND_HALF_UP, localcontext
from pathlib import Path

SERVERS = ("zig", "go", "java")
LABEL = {"zig": "Zig", "go": "Go", "java": "Java JVM", "native": "Java native"}
COMMON = ("S3.GET-1KiB", "S3.PUT-1KiB", "S3.GET-64KiB", "DDB.GetItem-hot", "DDB.GetItem-128",
          "DDB.PutItem-128", "DDB.Query-8", "Events.Pattern", "Kinesis.Describe", "States.Describe",
          "Lambda.GetFunction", "SQS.Cycle")
VECTORS = "Vectors.Search-64"
CASES = list(itertools.product((*COMMON, VECTORS), ("1", "8")))
MEDIAN = statistics.median
PROCESS = ("startup_ms", "initial_rss_kib", "final_rss_kib", "peak_rss_kib", "host_busy_pct")


def servers(rows):
    return (*SERVERS, "native") if any(r["server"] == "native" for r in rows) else SERVERS


def read(path, rounds=None, *, required=None):
    with path.open() as file:
        rows = list(csv.DictReader(file))
    names = required or servers(rows)
    if rounds is None:
        rounds = 8 if "native" in names else 6
    return validate(rows, [(i, name) for i in range(1, rounds + 1) for name in names])


def validate(rows, schedule):
    expected = {(str(i), name, op, n)
                for i, name in schedule for op, n in CASES
                if op != VECTORS or name not in ("java", "native")}
    actual = {(r["round"], r["server"], r["op"], r["clients"]) for r in rows}
    if not expected or actual != expected or len(rows) != len(expected) or len({r["operations"] for r in rows}) != 1:
        raise SystemExit("Incomplete, duplicated or inconsistent measurements")
    sizes, processes = {}, {}
    for r in rows:
        count = int(r["operations"])
        if count <= 0 or count % 8 or int(r["requests"]) != count * (3 if r["op"] == "SQS.Cycle" else 1):
            raise SystemExit("Incorrect operation or request count")
        if not 0 < float(r["p50_us"]) <= float(r["p95_us"]) <= float(r["p99_us"]) < math.inf:
            raise SystemExit("Invalid latency quantiles")
        if not 0 < float(r["ops_s"]) < math.inf or not 0 < float(r["startup_ms"]) < math.inf:
            raise SystemExit("Invalid throughput or startup time")
        if int(r["bytes"]) <= 0 or sizes.setdefault(r["server"], r["bytes"]) != r["bytes"]:
            raise SystemExit("Invalid or inconsistent artifact size")
        proc = tuple(r.get(field) for field in PROCESS)
        if processes.setdefault((r["round"], r["server"]), proc) != proc:
            raise SystemExit("Inconsistent metrics within one server process")
        if r.get("host_busy_pct") and not 0 <= float(r["host_busy_pct"]) <= 100:
            raise SystemExit("Invalid CPU utilization")
        if r.get("peak_rss_kib") and int(r["peak_rss_kib"]) < max(int(r["initial_rss_kib"]), int(r["final_rss_kib"])):
            raise SystemExit("Resident high-water mark is below a reading")
    return rows


def comparisons(rows, field="ops_s"):
    """Ratio of medians and the individual ratios for the same trial numbers."""
    values = {(r["op"], r["clients"], r["server"], r["round"]): float(r[field]) for r in rows}
    trials = sorted({r["round"] for r in rows}, key=int)
    others = servers(rows)[1:]
    for op, clients in CASES:
        zig = [values[op, clients, "zig", r] for r in trials]
        for other in others:
            if op == VECTORS and other != "go":
                continue
            baseline = [values[op, clients, other, r] for r in trials]
            paired = [a / b for a, b in zip(zig, baseline)]
            yield (op, clients, other), (MEDIAN(zig) / MEDIAN(baseline), paired)


def display(value, digits=2):
    """Match the explorer's en-US number formatter, including exact halfway values."""
    number = Decimal(str(value))
    with localcontext() as context:
        context.prec = max(context.prec, number.adjusted() + digits + 2)
        return f"{number.quantize(Decimal(1).scaleb(-digits), rounding=ROUND_HALF_UP):,}"


def table(rows):
    names = servers(rows)
    headers = ["Operation", "Clients", *(LABEL[s] for s in names), *("Zig / " + LABEL[s] for s in names[1:])]
    yield "| " + " | ".join(headers) + " |"
    yield "|---|" + "---:|" * (len(headers) - 1)
    ratios = dict(comparisons(rows))
    for op, n in CASES:
        cells = []
        for name in names:
            group = [r for r in rows if (r["server"], r["op"], r["clients"]) == (name, op, n)]
            if not group:
                cells.append("—")
                continue
            rate, p50, p95 = [MEDIAN(float(row[key]) for row in group) for key in ("ops_s", "p50_us", "p95_us")]
            cells.append(f"{display(rate, 0)} ({display(p50)} / {display(p95)})")
        for name in names[1:]:
            pair = ratios.get((op, n, name))
            cells.append(f"{display(pair[0])}×" if pair else "—")
        yield f"| {op} | {n} | {' | '.join(cells)} |"


def outcomes(rows):
    """Count cases and same-round wins separately. Each case has equal weight."""
    yield ("| Compared with | Higher median throughput | Led every round | Faster paired runs | "
           "Lower p50 | Lower p95 | Lower p99 | Throughput ratio range |")
    yield "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |"
    rates = dict(comparisons(rows))
    latency = [dict(comparisons(rows, field)) for field in ("p50_us", "p95_us", "p99_us")]
    for name in servers(rows)[1:]:
        keys = [k for k in rates if k[2] == name]
        ratios, trials = zip(*(rates[k] for k in keys))
        n = len(keys)
        wins = sum(x > 1 for x in ratios)
        every = sum(min(group) > 1 for group in trials)
        paired = [x for group in trials for x in group]
        lower = [sum(metric[k][0] < 1 for k in keys) for metric in latency]
        yield (f"| {LABEL[name]} | {wins}/{n} | {every}/{n} | {sum(x > 1 for x in paired)}/{len(paired)} | "
               + " | ".join(f"{count}/{n}" for count in lower)
               + f" | {display(min(ratios))}–{display(max(ratios))}× |")


def resources(rows):
    """Each process contributes one reading regardless of workload count."""
    yield "| Build | Bytes | MiB | First successful request | Initial RSS | Final RSS | Peak RSS | Host busy range |"
    yield "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |"
    for name in servers(rows):
        processes = {r["round"]: r for r in rows if r["server"] == name}
        size = int(processes["1"]["bytes"])
        cells = [LABEL[name], f"{size:,}", display(size/2**20)]
        for field in PROCESS:
            values = [float(r[field]) for r in processes.values() if r.get(field)]
            if len(values) != len(processes):
                cells.append("—")
            elif field == "startup_ms":
                cells.append(f"{display(MEDIAN(values))} ms")
            elif field == "host_busy_pct":
                cells.append(f"{display(min(values))}–{display(max(values))}%")
            else:
                cells.append(f"{display(MEDIAN(values)/1024)} MiB")
        yield "| " + " | ".join(cells) + " |"


def main():
    path = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).with_name("results.csv")
    rows = read(path, int(sys.argv[2]) if len(sys.argv) > 2 else None)
    print(f"{sum(int(r['operations']) for r in rows):,} timed operations across "
          f"{sum(int(r['requests']) for r in rows):,} timed HTTP requests")
    for render in (resources, outcomes, table):
        print()
        print(*render(rows), sep="\n")


if __name__ == "__main__":
    main()
