"""Fast, deterministic tests for the benchmark harness, separate from measurements."""
from contextlib import redirect_stdout
import csv
import io
import json
from pathlib import Path
import tempfile
import unittest
from xml.etree import ElementTree as ET

import chart
import explorer
import run
import summary
import targets


def fixture(native):
    for trial in (1, 2):
        for server in summary.SERVERS + (("native",) if native else ()):
            for workload, clients in summary.CASES:
                if workload == summary.VECTORS and server not in ("zig", "go"):
                    continue
                yield dict(round=trial, server=server, op=workload, clients=clients,
                           bytes=123, operations=8, requests=24 if workload == "SQS.Cycle" else 8,
                           p50_us=10, p95_us=22, p99_us=30, startup_ms=14,
                           ops_s=(100 if trial == 1 else 200) if server == "zig" else 80,
                           initial_rss_kib=1, final_rss_kib=3, peak_rss_kib=4, host_busy_pct=65)


class Matrix(unittest.TestCase):
    def check(self, rows, *, required=None):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "results.csv"
            with path.open("w") as handle:
                output = csv.DictWriter(handle, fieldnames=rows[0].keys())
                output.writeheader()
                output.writerows(rows)
            return summary.read(path, 2, required=required)

    def test_rotation(self):
        names = list(summary.SERVERS)
        for count in (3, 4):
            if count == 4:
                names.append("native")
            orders = [run.server_order(names, i) for i in range(count)]
            for order in orders:
                self.assertCountEqual(order, names)
            for position in zip(*orders):
                self.assertCountEqual(position, names)
            if count == 4:
                pairs = [pair for order in orders for pair in zip(order, order[1:])]
                self.assertEqual(len(set(pairs)), count * (count - 1))

    def test_three_and_four_builds(self):
        for native in (False, True):
            rows = self.check(list(fixture(native)))
            ratios = dict(summary.comparisons(rows))
            self.assertEqual(len(ratios), 74 if native else 50)
            self.assertEqual(ratios[summary.COMMON[0], "8", "go"], (1.875, [1.25, 2.5]))
            self.assertNotIn((summary.VECTORS, "8", "java"), ratios)
            self.assertNotIn((summary.VECTORS, "8", "native"), ratios)
            self.assertEqual(len(list(summary.table(rows))), 28)
            with redirect_stdout(io.StringIO()) as buf:
                chart.render(rows, 2)
            doc = ET.fromstring(buf.getvalue())
            self.assertEqual(len(doc.findall("{*}g")), len(ratios))

    def test_reject_incomplete_or_invalid_data(self):
        rows = list(fixture(True))
        for bad in (rows[1:], rows + [rows[0]], rows[:-1] + [rows[0]]):
            with self.assertRaises(SystemExit):
                self.check(bad)
        for key, value in (("ops_s", "nan"), ("p50_us", 30), ("requests", 24), ("operations", 1),
                           ("startup_ms", 123), ("bytes", 124), ("host_busy_pct", 103), ("peak_rss_kib", 2)):
            with self.subTest(key=key), self.assertRaises(SystemExit):
                self.check([{**rows[0], key: value}, *rows[1:]])

    def test_explorer_preserves_series_and_builds(self):
        for native in (False, True):
            rows = list(fixture(native))
            for idx, row in enumerate(rows):
                row["p50_us"] = 10 + idx / 1000
            rows = self.check(rows[::-1])  # Build and trial order must be recovered from the fields.
            page = explorer.render(rows)
            encoded = page.split('<script type="application/json" id="samples">')[1].split("</script>")[0]
            parsed = json.loads(encoded)
            self.assertEqual(parsed["rounds"], 2)
            self.assertEqual(parsed["total"], len(rows) * 8)
            self.assertEqual(list(parsed["builds"]), list(summary.servers(rows)))
            self.assertEqual(len(parsed["workloads"]), len(summary.CASES) // 2)
            for name, build in parsed["builds"].items():
                self.assertEqual(build["process"]["host_busy_pct"], [65, 65])
                self.assertEqual(build["bytes"], 123)
                for i, (op, n) in enumerate(summary.CASES):
                    samples = build["series"][i]
                    if op == summary.VECTORS and name not in ("zig", "go"):
                        self.assertIsNone(samples)
                        continue
                    values = [r for r in rows if (r["server"], r["op"], r["clients"]) == (name, op, n)]
                    self.assertEqual(samples, [[float(r[f]) for f in explorer.MEASURES] for r in reversed(values)])

    def test_cpu_uses_the_interval(self):
        self.assertEqual(run.cpu_percent((3, 10), (10, 20)), "70.00")
        self.assertEqual(run.cpu_percent(None, (10, 20)), "")

    def test_target_series_checks_both_architectures_and_vector_cases(self):
        rows = []
        for r in fixture(False):
            if r["server"] in ("zig", "go"):
                for name in targets.BUILDS:
                    if name.startswith(r["server"] + "-"):
                        rows.append(dict(r, server=name))
        with self.assertRaises(SystemExit):
            self.check(rows)
        with self.assertRaises(SystemExit):
            self.check(rows[:-1], required=targets.BUILDS)
        measurements = self.check(rows, required=targets.BUILDS)
        self.assertEqual(len(measurements), len(targets.BUILDS) * 2 * len(summary.CASES))
        with redirect_stdout(io.StringIO()) as output:
            targets.report(measurements, 2)
        self.assertIn("Zig v2 / Go v2 | 26/26 | 26/26 | 52/52", output.getvalue())
        self.assertIn("Go v2 / Go v1 | 0/26 | 0/26 | 0/52", output.getvalue())


if __name__ == "__main__":
    unittest.main()
