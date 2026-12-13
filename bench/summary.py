"""Summarize a complete CSV from compare.sh, checking the measurement matrix."""
import csv
import itertools
import statistics
import sys
from pathlib import Path

path = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).with_name("results.csv")
with path.open() as file:
    rows = list(csv.DictReader(file))
servers = ("zig", "go", "java")
cases = list(itertools.product(("GET", "PUT", "GetItem"), ("1", "8")))
rounds = range(1, int(sys.argv[2]) + 1 if len(sys.argv) > 2 else 4)
expected = {(str(i), name, op, n) for i, name, (op, n) in itertools.product(rounds, servers, cases)}
actual = {(r["round"], r["server"], r["op"], r["clients"]) for r in rows}
if expected != actual or len(rows) != len(expected) or len({r["requests"] for r in rows}) != 1:
    raise SystemExit("Incomplete, duplicated or inconsistent measurements")
print(sum(int(r["requests"]) for r in rows), "timed requests")
for server in servers:
    size, = {int(r["bytes"]) for r in rows if r["server"] == server}
    print(server, size, "bytes")
print("| Operation | Clients | Zig | Go | Java | Zig / Go | Zig / Java |")
print("|---|---:|---:|---:|---:|---:|---:|")
for op, n in cases:
    cells, rates = [], []
    for server in servers:
        group = [r for r in rows if (r["server"], r["op"], r["clients"]) == (server, op, n)]
        rate, p50, p95 = [statistics.median(float(row[key]) for row in group)
                          for key in ("rps", "p50_us", "p95_us")]
        rates.append(rate)
        cells.append(f"{rate:,.0f} ({p50:.1f} / {p95:.1f})")
    print(f"| {op} | {n} | {' | '.join(cells)} | {rates[0]/rates[1]:.2f}× | {rates[0]/rates[2]:.2f}× |")
