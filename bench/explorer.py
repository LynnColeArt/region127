"""Refresh the data block in a standalone copy of the offline benchmark explorer."""
import argparse
import json
from pathlib import Path

from chart import LABELS
from summary import CASES, LABEL, PROCESS, VECTORS, read, servers

PAGE = Path(__file__).with_suffix(".html")
MEASURES = ("ops_s", "p50_us", "p95_us", "p99_us")


def dataset(rows):
    order = sorted({r["round"] for r in rows}, key=int)
    counts = sum(int(r["operations"]) for r in rows)
    data = {"rounds": len(order), "total": counts, "workloads": LABELS, "builds": {}}
    for key in servers(rows):
        selected = [r for r in rows if r["server"] == key]
        processes = {r["round"]: r for r in selected}
        by_case = {(r["op"], r["clients"], r["round"]): r for r in selected}
        metrics = {}
        for field in PROCESS:
            column = [processes[i].get(field) for i in order]
            metrics[field] = [float(n) for n in column] if all(column) else []
        series = []
        for op, n in CASES:
            if op == VECTORS and key not in ("go", "zig"):
                series.append(None)
            else:
                series.append([[float(by_case[op, n, i][field]) for field in MEASURES] for i in order])
        data["builds"][key] = {"name": LABEL[key], "bytes": int(selected[0]["bytes"]),
                               "process": metrics, "series": series}
    return data


def render(rows):
    start = '<script type="application/json" id="samples">'
    before, rest = PAGE.read_text(encoding="utf-8").split(start)
    _, after = rest.split("</script>", 1)
    # The only strings included are known labels from the validator and chart.
    encoded = json.dumps(dataset(rows), allow_nan=False, separators=(",", ":")).replace("<", "\\u003c")
    return before + start + encoded + "</script>" + after


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("csv", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--rounds", type=int)
    args = parser.parse_args()
    if args.output.resolve() == args.csv.resolve():
        parser.error("choose an output different from the input CSV")
    args.output.write_text(render(read(args.csv, args.rounds)), encoding="utf-8")
