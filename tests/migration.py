"""Import snapshots produced by a real Flocigo executable, then restart Zig."""
import argparse
import json
from pathlib import Path
import subprocess
import tempfile
import unittest

from support import ROOT, Server
from test_ddb import TABLE, PK, comparison, definitions, key, put, schema, spec

IMPORTER = ROOT / "zig-out/bin/region127-import-go"
GO = None


class Migration(unittest.TestCase):
    def setUp(self):
        folder = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.source = folder / "go"
        self.dest = folder / "zig"
        self.source.mkdir()
        self.snapshot = self.dest / "region127-v1.json"

    def seed(self, dynamo=True, events=True):
        with Server(GO, flags=("-data-dir", str(self.source))) as go:
            if dynamo:
                self.description = go.api("ddb", "CreateTable", dict(
                    TableName=TABLE, AttributeDefinitions=definitions(pk="S", sk="N", category="S", timestamp="N"),
                    KeySchema=schema("pk", "sk"), BillingMode="PAY_PER_REQUEST",
                    StreamSpecification=dict(StreamEnabled=True, StreamViewType="KEYS_ONLY"),
                    GlobalSecondaryIndexes=[dict(IndexName="categories", KeySchema=schema("category", "sk"),
                                                 Projection=dict(ProjectionType="ALL"))],
                    LocalSecondaryIndexes=[dict(IndexName="bytime", KeySchema=schema("pk", "timestamp"),
                                                Projection=dict(ProjectionType="KEYS_ONLY"))]))["TableDescription"]
                for n in (2, 10, 1):
                    go.api("ddb", "PutItem", put(n, category={"S": "books"}, timestamp={"N": str(-n)},
                                                 tags={"SS": ["a", "b"]}, payload={"B": "AQID"}))
                go.api("ddb", "CreateTable", dict(
                    TableName="people", KeySchema=[dict(AttributeName="pk", KeyType="HASH")],
                    AttributeDefinitions=definitions(pk="S"), BillingMode="PROVISIONED",
                    ProvisionedThroughput=dict(ReadCapacityUnits=3, WriteCapacityUnits=4)))
                go.api("ddb", "PutItem", dict(TableName="people", Item={"pk": {"S": "snow 雪"}}))
            if events:
                go.api("eventbridge", "CreateEventBus", dict(Name="team"))
                go.api("eventbridge", "PutRule", dict(EventBusName="team", Name="matched", Description="sample",
                                                      EventPattern='{"source":["app"]}', State="DISABLED"))
                go.api("eventbridge", "PutRule", dict(Name="scheduled", ScheduleExpression="rate(1 minute)"))
                self.bus = go.api("eventbridge", "DescribeEventBus", dict(Name="team"))
                self.rule = go.api("eventbridge", "DescribeRule", dict(EventBusName="team", Name="matched"))
                self.schedule = go.api("eventbridge", "DescribeRule", dict(Name="scheduled"))
        self.files = {p: p.read_bytes() for p in self.source.rglob("*.json")}

    def migrate(self, expected_error=None):
        originals = {p: p.read_bytes() for p in self.source.rglob("*") if p.is_file()}
        result = subprocess.run([IMPORTER, self.source, self.dest], timeout=10, capture_output=True)
        self.assertEqual(result.returncode, 1 if expected_error else 0, result.stderr)
        if expected_error:
            self.assertIn(expected_error.encode(), result.stderr)
        self.assertEqual(originals, {p: p.read_bytes() for p in self.source.rglob("*") if p.is_file()})

    def test_live_round_trip(self):
        self.seed()
        self.migrate()
        initial = self.snapshot.read_bytes()
        self.migrate("PathAlreadyExists")
        self.assertEqual(initial, self.snapshot.read_bytes())
        for attempt in range(2):
            with Server(flags=("-data-dir", str(self.dest))) as zig:
                desc = zig.api("ddb", "DescribeTable", dict(TableName=TABLE))["Table"]
                self.assertEqual(desc["TableId"], self.description["TableId"])
                self.assertAlmostEqual(desc["CreationDateTime"], self.description["CreationDateTime"], places=2)
                self.assertEqual(desc["StreamSpecification"]["StreamViewType"], "KEYS_ONLY")
                self.assertEqual(desc["ItemCount"], 3 + attempt)
                capacity = zig.api("ddb", "DescribeTable", dict(TableName="people"))["Table"]["ProvisionedThroughput"]
                self.assertEqual((capacity["ReadCapacityUnits"], capacity["WriteCapacityUnits"]), (3, 4))
                self.assertEqual(zig.api("ddb", "GetItem", spec(1))["Item"]["payload"], {"B": "AQID"})
                self.assertIn("Item", zig.api("ddb", "GetItem", dict(TableName="people", Key={"pk": {"S": "snow 雪"}})))
                by_c = zig.api("ddb", "Query", dict(TableName=TABLE, IndexName="categories",
                                                   KeyConditions=dict(category=comparison("EQ", {"S": "books"}))))
                by_time = zig.api("ddb", "Query", dict(TableName=TABLE, IndexName="bytime",
                                                       KeyConditions=dict(pk=comparison("EQ", PK))))
                self.assertEqual([row["sk"] for row in by_c["Items"]], [key(i)["sk"] for i in (1, 2, 10)])
                self.assertEqual([row["sk"] for row in by_time["Items"]], [key(i)["sk"] for i in (10, 2, 1)])
                self.assertEqual(zig.api("eventbridge", "DescribeEventBus", dict(Name="team")), self.bus)
                self.assertEqual(zig.api("eventbridge", "DescribeRule", dict(Name="matched", EventBusName="team")), self.rule)
                self.assertEqual(zig.api("eventbridge", "DescribeRule", dict(Name="scheduled")), self.schedule)
                if not attempt:
                    zig.api("ddb", "PutItem", put(3))
                else:
                    self.assertEqual(zig.api("ddb", "GetItem", spec(3))["Item"], key(3))
                # The Zig server creates the durable S3 folder on first start.
                self.assertEqual(sorted(p.name for p in self.dest.iterdir()),
                                 ["region127-v1.json", "s3-objects"])
        self.assertEqual(self.files, {p: p.read_bytes() for p in self.source.rglob("*.json")})

    def test_preserves_legacy_destination(self):
        self.seed(dynamo=False)
        self.dest.mkdir()
        legacy = self.dest / "flocizig-v1.json"
        legacy.write_bytes(b"{}")
        self.migrate("PathAlreadyExists")
        self.assertFalse(self.snapshot.exists())
        self.assertEqual(legacy.read_bytes(), b"{}")
        self.snapshot.write_bytes(b"{ }")
        self.migrate("AmbiguousSnapshots")
        self.assertEqual(self.snapshot.read_bytes(), b"{ }")
        self.assertEqual(legacy.read_bytes(), b"{}")

    def test_single_service(self):
        self.seed(events=False)
        self.migrate()
        with Server(flags=("-data-dir", str(self.dest))) as zig:
            self.assertEqual(zig.api("ddb", "ListTables")["TableNames"], ["people", TABLE])
            self.assertEqual(zig.api("eventbridge", "DescribeEventBus")["Name"], "default")

    def test_invalid_input_never_publishes_partial_output(self):
        self.migrate("NoFlocigoSnapshots")
        self.seed()
        path = self.source / "eventbridge/store.json"
        doc = json.loads(path.read_bytes())
        doc["version"] = 2
        path.write_text(json.dumps(doc))
        self.migrate("UnsupportedSnapshotVersion")
        self.assertFalse(self.snapshot.exists())
        path.write_bytes(self.files[path])
        path = self.source / "ddb/store.json"
        doc = json.loads(path.read_bytes())
        items = doc["Tables"][TABLE]["Items"]
        items["duplicate"] = next(iter(items.values()))
        path.write_text(json.dumps(doc))
        self.migrate("DuplicateKey")
        self.assertFalse(self.snapshot.exists())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("go", type=Path)
    GO = parser.parse_args().go.resolve()
    unittest.main(argv=["migration.py"])
