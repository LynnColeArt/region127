"""Fast, deterministic tests for the benchmark harness, separate from measurements."""
from argparse import Namespace
from contextlib import redirect_stderr, redirect_stdout
import csv
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
from xml.etree import ElementTree as ET

import chart
import checkpoint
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
            self.assertEqual(list(summary.outcomes(rows))[2],
                             "| Go | 26/26 | 26/26 | 52/52 | 0/26 | 0/26 | 0/26 | 1.88–1.88× |")
            self.assertIn("14.00 ms", list(summary.resources(rows))[2])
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

    def test_round_half_up_for_the_browser_and_report(self):
        self.assertEqual(summary.display(4.465), "4.47")
        self.assertEqual(summary.display(10.125), "10.13")
        self.assertEqual(summary.display(1234.5, 0), "1,235")
        self.assertEqual(summary.display(1), "1.00")

    def test_cpu_uses_the_interval(self):
        self.assertEqual(run.cpu_percent((3, 10), (10, 20)), "70.00")
        self.assertEqual(run.cpu_percent(None, (10, 20)), "")

    @staticmethod
    def target_rows():
        rows = []
        for r in fixture(False):
            if r["server"] in ("zig", "go"):
                for name in targets.BUILDS:
                    if name.startswith(r["server"] + "-"):
                        rows.append(dict(r, server=name))
        return rows

    def test_target_series_checks_both_architectures_and_vector_cases(self):
        rows = self.target_rows()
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

    def test_checkpoint_restart_requires_complete_processes_and_same_artifacts(self):
        for names, data in ((summary.SERVERS + ("native",), list(fixture(True))),
                            (targets.BUILDS, self.target_rows())):
            with self.subTest(names=names), tempfile.TemporaryDirectory() as tmp, \
                    patch("checkpoint.subprocess.check_output", return_value="test JVM"):
                root = Path(tmp)
                args = Namespace(count=8, rounds=2)
                for name in (*names, "driver"):
                    binary = root / name
                    setattr(args, name.replace("-", "_"), binary)
                    if name == "java":
                        binary.mkdir()
                        binary = binary / "quarkus-run.jar"
                    binary.write_bytes(b"x"*123)
                sizes = dict.fromkeys(names, 123)
                schedule = [(i+1, name) for i in range(2) for name in run.server_order(names, i)]
                measured = []

                def fake_run(config, name, trial, size, out):
                    self.assertEqual(config.count, 8)
                    self.assertEqual(size, 123)
                    if len(measured) == 2 and not retry:
                        out.writerow(["interrupted"])
                        raise KeyboardInterrupt
                    for row in data:
                        if row["round"] == trial and row["server"] == name:
                            out.writerow([row[k] for k in run.HEADER])
                    measured.append((trial, name))

                failed = io.StringIO()
                retry = False
                with patch.object(run, "run", side_effect=fake_run), redirect_stderr(io.StringIO()):
                    with self.assertRaises(KeyboardInterrupt):
                        checkpoint.create(root, args, sizes, csv.writer(failed))
                    self.assertEqual(failed.getvalue(), "")
                    self.assertEqual(measured, schedule[:2])
                    folder = root / "checkpoints"
                    first, _ = sorted(folder.glob("*.csv"))
                    saved = first.read_bytes()
                    first.write_bytes(saved.splitlines(keepends=True)[0])
                    with self.assertRaises(SystemExit):
                        checkpoint.resume(root, csv.writer(failed))
                    first.write_bytes(saved)
                    self.assertEqual(measured, schedule[:2])
                    retry = True
                    outputs = []
                    for _ in range(2):
                        result = io.StringIO()
                        checkpoint.resume(root, csv.writer(result))
                        outputs.append(result.getvalue())
                        self.assertEqual(measured, schedule)
                    self.assertEqual(outputs[0], outputs[1])
                    actual = list(csv.DictReader(io.StringIO(outputs[0])))
                    self.assertEqual(len(actual), len(data))
                    self.assertTrue(summary.validate(actual, schedule))
                    args.driver.write_bytes(b"y"*123)
                    with self.assertRaisesRegex(SystemExit, "changed"):
                        checkpoint.resume(root, csv.writer(failed))
                    self.assertEqual(failed.getvalue(), "")


class PublishedResults(unittest.TestCase):
    directory = Path(__file__).resolve().parent

    def test_server_reports_match_measurements(self):
        for suffix, report, rounds, plot in (
            ("", "../BENCHMARKS.md", 8, "comparison.svg"),
            ("-jvm", "JVM.md", 6, "jvm.svg"),
            ("-before-allocator", "BEFORE.md", 8, None),
        ):
            with self.subTest(report=report):
                required = summary.SERVERS if rounds == 6 else (*summary.SERVERS, "native")
                rows = summary.read(self.directory / f"results{suffix}.csv", rounds, required=required)
                content = (self.directory / report).read_text(encoding="utf-8")
                for render in (summary.outcomes, summary.resources):
                    self.assertIn("\n".join(render(rows)), content, render.__name__)
                if plot:
                    self.assertIn("\n".join(summary.table(rows)), content)
                    with redirect_stdout(io.StringIO()) as output:
                        chart.render(rows, rounds)
                    self.assertEqual((self.directory / plot).read_text(encoding="utf-8"), output.getvalue())
                if not suffix:
                    self.assertEqual(explorer.PAGE.read_text(encoding="utf-8"), explorer.render(rows))

    def test_target_tables_match_measurements(self):
        rows = summary.read(self.directory / "results-targets.csv", 8, required=targets.BUILDS)
        with redirect_stdout(io.StringIO()) as output:
            targets.report(rows, 8)
        self.assertIn(output.getvalue().strip(), (self.directory / "TARGETS.md").read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
