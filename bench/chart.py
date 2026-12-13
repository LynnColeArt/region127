"""Render a standalone, dependency-free SVG from a validated benchmark CSV."""
from html import escape
import math
from pathlib import Path
import sys

from summary import COMMON, LABEL, VECTORS, comparisons, display, read, servers

COLORS = {"go": "#066c86", "java": "#ae4c11", "native": "#6746a5"}
LABELS = ("S3 GET, 1 KiB", "S3 PUT, 1 KiB", "S3 GET, 64 KiB", "DynamoDB GetItem, hot",
          "DynamoDB GetItem, 128 keys", "DynamoDB PutItem, 128 keys", "DynamoDB Query, 8 items",
          "EventBridge pattern", "Kinesis DescribeStream", "States DescribeStateMachine",
          "Lambda GetFunction", "SQS message cycle", "Vector search, 64 vectors")


def text(x, y, label, size=15, color="#17283c", anchor="start", bold=False):
    weight = ' font-weight="bold"' if bold else ""
    print(f'<text x="{x}" y="{y}" fill="{color}" font-size="{size}" text-anchor="{anchor}"{weight}>'
          f'{escape(label)}</text>')


def line(x1, y1, x2, y2, stroke, width=1):
    print(f'<path d="M{x1:.1f},{y1} L{x2:.1f},{y2}" stroke="{stroke}" stroke-width="{width}"/>')


def render(rows, rounds):
    points = {key: (ratio, min(paired), max(paired)) for key, (ratio, paired) in comparisons(rows)}
    others = servers(rows)[1:]
    top, step = 165, 13 + 21 * len(others)
    end = top + len(LABELS) * step
    height = end + 70
    low = min(-1, math.floor(math.log2(min(p[1] for p in points.values()))))
    high = max(1, math.ceil(math.log2(max(p[2] for p in points.values()))))
    print(f'<svg xmlns="http://www.w3.org/2000/svg" width="1280" height="{height}" viewBox="0 0 1280 {height}" '
          'role="img" aria-labelledby="title desc" font-family="DejaVu Sans, sans-serif">')
    print('<title id="title">Flocizig throughput relative to Flocigo and Floci</title>')
    print('<desc id="desc">A log scale shows ratios of median throughput and the range of paired trials. '
          'Values above one favor Zig. The accompanying report gives the numerical results.</desc>')
    print('<rect width="1280" height="100%" fill="#ffffff"/>')
    text(30, 44, "Flocizig throughput relative to Go and Java", 28, bold=True)
    text(30, 75, "Values above 1× favor Zig. The horizontal axis doubles at each tick.", 17)
    for i, name in enumerate(others):
        x = 1280 - (len(others) - i) * 182
        print(f'<circle cx="{x}" cy="55" r="6" fill="{COLORS[name]}"/>')
        text(x + 13, 60, "Zig / " + LABEL[name], 15, COLORS[name], bold=True)
    for row, label in enumerate(LABELS):
        y = top + row * step
        if row % 2 == 0:
            print(f'<rect x="16" y="{y}" width="1248" height="{step}" fill="#f2f6fa"/>')
        text(30, y + step // 2 + 6, label)
    for group, clients in enumerate(("1", "8")):
        left = 303 + group * 488
        width = 360

        def x(value):
            return left + (math.log2(value) - low) * width / (high - low)

        text(left + width / 2, 119, "1 client" if clients == "1" else "8 clients", 19, anchor="middle", bold=True)
        for power in range(low, high + 1):
            tick = 2 ** power
            strong = tick == 1
            text(x(tick), top - 11, f"{tick:g}×", 13, anchor="middle", bold=strong)
            line(x(tick), top, x(tick), end, "#718195" if strong else "#d0dae4", 2 if strong else 1)
        for row, op in enumerate((*COMMON, VECTORS)):
            for i, other in enumerate(others):
                color = COLORS[other]
                y = top + row * step + 17 + i * 21
                if (op, clients, other) not in points:
                    text(left + width + 78, y + 5, "n/a", 14, "#677585", "end")
                    continue
                ratio, lo, hi = points[op, clients, other]
                print(f'<g><title>{op} at concurrency {clients}, Zig / {LABEL[other]} {ratio:.3f}×, '
                      f'paired range {lo:.3f}× to {hi:.3f}×</title>')
                line(x(lo), y, x(hi), y, color, 2)
                for v in (lo, hi):
                    line(x(v), y - 4, x(v), y + 4, color)
                print(f'<circle cx="{x(ratio):.1f}" cy="{y}" r="6" stroke="white" stroke-width="1.5" fill="{color}"/>')
                text(left + width + 78, y + 5, f"{display(ratio)}×", 14, color, "end", True)
                print("</g>")
    text(30, end + 29, f"Dots show ratios of median operations per second. Lines span the {rounds} individual round ratios.", 15)
    text(30, end + 53, "SQS uses three HTTP requests per cycle. Java returned an unknown operation for vector bucket creation.", 14, "#52657a")
    print("</svg>")


if __name__ == "__main__":
    path = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).with_name("results.csv")
    rows = read(path, int(sys.argv[2]) if len(sys.argv) > 2 else None)
    render(rows, len({r["round"] for r in rows}))
