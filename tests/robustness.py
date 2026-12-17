"""Defensive checks for input types, stored state and response ownership."""
from concurrent.futures import ThreadPoolExecutor
from hashlib import md5
import json
from pathlib import Path
import random
import subprocess
import tempfile
import unittest

from support import Server, TARGETS

TABLE = dict(TableName="users", KeySchema=[dict(AttributeName="id", KeyType="HASH")],
             AttributeDefinitions=[dict(AttributeName="id", AttributeType="S")])
KEY = {"id": {"S": "row"}}


class Robustness(unittest.TestCase):
    def test_legacy_snapshot_uses_one_file(self):
        with tempfile.TemporaryDirectory() as directory:
            flags = ["-data-dir", directory]
            current = Path(directory) / "region127-v1.json"
            legacy = Path(directory) / "flocizig-v1.json"
            with Server(flags=flags) as s:
                s.api("ddb", "CreateTable", TABLE)
            current.rename(legacy)
            with Server(flags=flags) as s:
                self.assertEqual(s.api("ddb", "ListTables")["TableNames"], ["users"])
                s.api("ddb", "PutItem", dict(TableName="users", Item=KEY))
            self.assertFalse(current.exists())
            with Server(flags=flags) as s:
                self.assertEqual(s.api("ddb", "GetItem", dict(TableName="users", Key=KEY))["Item"], KEY)
            original = legacy.read_bytes()
            current.write_bytes(b"{}")
            result = subprocess.run([s.exe, "-addr", "127.0.0.1:0", *flags], capture_output=True, timeout=5)
            self.assertEqual(result.returncode, 1)
            self.assertIn(b"AmbiguousSnapshots", result.stderr)
            self.assertEqual(legacy.read_bytes(), original)
            self.assertEqual(current.read_bytes(), b"{}")

    def test_shape_boundaries(self):
        with Server() as s:
            body = b'{"unknown":[' + b'0,' * 262144 + b'0]}'
            s.request("POST", "/ddb/", body, {"X-Amz-Target": "DynamoDB_20120810.ListTables"}, 400)
            self.assertEqual(s.api("ddb", "ListTables")["TableNames"], [])
            # Accommodate the enclosing machine document when saving a definition.
            payload = dict(name="deep", definition='{"States":' + "[" * 63 + "]" * 63 + "}")
            s.api("sfn", "CreateStateMachine", payload, status=400)
            self.assertEqual(s.api("sfn", "ListStateMachines")["stateMachines"], [])
            # Punctuation inside a string has no effect on the shape bound.
            text = ',{["\\' * 90000
            s.api("ddb", "ListTables", {"unknown": text})
            s.check()

    def test_corrupt_snapshot_stays_untouched(self):
        with tempfile.TemporaryDirectory() as directory, Server() as s:
            path = Path(directory) / "region127-v1.json"
            for invalid in (b"{", b"[]", b'{"item/table/key":"{}"', b'{"unknown/hello":"{}"}',
                            b'{"ddb/table":"[]"}', b'{"schema/table":"false"}',
                            b'{"ddb_tags/table//arn":"{\\"k\\":1}"}', b'{"item/table/abc":"{\\"id\\":{\\"S\\":[]}}"}',
                            b'{"schedule/rule/x":"{\\"last\\":0}"}'):
                with self.subTest(snapshot=invalid):
                    path.write_bytes(invalid)
                    result = subprocess.run([s.exe, "-addr", "127.0.0.1:0", "-data-dir", directory],
                                            capture_output=True, timeout=4)
                    self.assertEqual(result.returncode, 1, result.stderr[-1000:])
                    self.assertNotIn(b"panic", result.stderr)
                    self.assertEqual(path.read_bytes(), invalid)

    def test_wrong_field_types(self):
        with Server() as s:
            s.api("ddb", "CreateTable", TABLE)
            s.api("ddb", "PutItem", dict(TableName="users", Item=KEY))
            s.api("kinesis", "CreateStream", dict(StreamName="jobs"))
            s.api("eventbridge", "PutRule", dict(Name="rule", EventPattern='{"source":["events"]}'))
            bucket = dict(vectorBucketName="samples")
            index = dict(bucket, indexName="things")
            s.api("s3vectors", "CreateVectorBucket", bucket)
            s.api("s3vectors", "CreateVectorIndex", dict(index, dimension=2))
            machine = s.api("sfn", "CreateStateMachine", dict(name="machine", definition=json.dumps(
                {"StartAt": "Foo", "States": {"Foo": {"Type": "Succeed"}}})))["stateMachineArn"]
            corpus = [
                ("ddb", "GetItem", dict(TableName="users", Key=KEY, ProjectionExpression="id")),
                ("ddb", "Query", dict(TableName="users", KeyConditions={
                    "id": dict(ComparisonOperator="EQ", AttributeValueList=[KEY["id"]])}, Limit=1)),
                ("ddb", "UpdateItem", dict(TableName="users", Key=KEY, UpdateExpression="SET other = :v",
                                            ExpressionAttributeValues={":v": {"S": "ok"}})),
                ("ddb", "TransactGetItems", dict(TransactItems=[{"Get": {"TableName": "users", "Key": KEY}}])),
                ("ddb", "UpdateTable", dict(TableName="users", GlobalSecondaryIndexUpdates=[])),
                ("ddb", "ExecuteStatement", dict(Statement="SELECT * FROM users WHERE id=?", Parameters=[KEY["id"]])),
                ("eventbridge", "TestEventPattern", dict(EventPattern='{"source":["events"]}',
                                                         Event='{"source":"events"}')),
                ("eventbridge", "PutEvents", dict(Entries=[{"Source": "events", "Detail": "{}"}])),
                ("eventbridge", "PutTargets", dict(Rule="rule", Targets=[{"Id": "queue", "Arn": "arn:aws:sqs:us-east-1:000000000000:jobs"}])),
                ("kinesis", "PutRecords", dict(StreamName="jobs", Records=[dict(PartitionKey="key", Data="dmFsdWU=")])),
                ("kinesis", "GetRecords", dict(ShardIterator="bad", Limit=1)),
                ("s3vectors", "PutVectors", dict(index, vectors=[dict(key="one", data=[0, 1])])),
                ("s3vectors", "ListVectors", dict(index, maxResults=1, segmentCount=1, segmentIndex=0)),
                ("s3vectors", "SearchVectors", dict(index, topK=1, queryVector=[0, 1], filter={})),
                ("sfn", "StartExecution", dict(stateMachineArn=machine, input="{}")),
            ]
            wrong = [None, [], {}, 0, -1, True, 1e300, 2**120, "\0", "!", [{"": None}], {"N": "1e999"}]
            for svc, op, template in corpus:
                for field in template:
                    for val in wrong:
                        with self.subTest(svc=svc, op=op, field=field, value=val):
                            headers = {"X-Amz-Target": f"{TARGETS[svc]}.{op}"}
                            payload = json.dumps({**template, field: val})
                            _, data = s.request("POST", f"/{svc}/", payload, headers, (200, 201, 400, 404, 409))
                            if data:
                                json.loads(data)
            s.check()
            self.assertEqual(s.api("ddb", "GetItem", dict(TableName="users", Key=KEY))["Item"]["id"], KEY["id"])

    def test_expression_errors_preserve_data(self):
        rng = random.Random(284)
        tokens = ["(", ")", "[", "]", ",", "0", "-1", "n", "#n", "=", ":", "SET", "ADD", "REMOVE",
                  "AND", "NOT", "IN", "contains", "size", "list_append", "if_not_exists", ":", "bad"]
        with Server() as s:
            s.api("ddb", "CreateTable", TABLE)
            s.api("ddb", "PutItem", dict(TableName="users", Item=KEY))
            for _ in range(250):
                expr = " ".join(rng.choices(tokens, k=rng.randrange(1, 32)))
                # A condition that is always false keeps even a syntactically
                # valid sequence from modifying the existing item.
                s.api("ddb", "UpdateItem", dict(TableName="users", Key=KEY, UpdateExpression=expr,
                                                ConditionExpression="attribute_not_exists(id)"), status=400)
            self.assertEqual(s.api("ddb", "GetItem", dict(TableName="users", Key=KEY))["Item"], KEY)

    def test_concurrent_transaction_snapshots(self):
        with Server() as s:
            s.api("ddb", "CreateTable", TABLE)
            keys = [{"id": {"S": name}} for name in ("left", "right")]

            def write(n):
                puts = [dict(Put=dict(TableName="users", Item=dict(k, generation={"N": str(n)}))) for k in keys]
                s.api("ddb", "TransactWriteItems", {"TransactItems": puts})

            def work(seed):
                reads = [dict(Get=dict(TableName="users", Key=k)) for k in keys]
                for n in range(30):
                    if seed % 4:
                        results = s.api("ddb", "TransactGetItems", {"TransactItems": reads}, path="/ddb")["Responses"]
                        self.assertEqual(results[0]["Item"]["generation"], results[1]["Item"]["generation"])
                    else:
                        write(seed * 100 + n)

            write(0)
            with ThreadPoolExecutor(max_workers=8) as pool:
                list(pool.map(work, range(8)))
            s.check()

    def test_response_bytes_survive_overwrite(self):
        with Server() as s:
            s.request("PUT", "/samples")
            data = [bytes([i]) * (32907 + i * 3079) for i in range(8)]
            by_tag = {'"' + md5(raw).hexdigest() + '"': (raw, str(i)) for i, raw in enumerate(data)}

            def write(i):
                s.request("PUT", "/samples/key", data[i], {"X-Amz-Meta-Version": str(i)})

            def worker(seed):
                for i in range(24):
                    if seed % 3 == 0:
                        write((seed + i) % len(data))
                    else:
                        res, value = s.request("GET", "/samples/key")
                        raw, version = by_tag[res.getheader("ETag")]
                        self.assertEqual(version, res.getheader("X-Amz-Meta-Version"))
                        self.assertEqual(raw, value)

            write(0)
            with ThreadPoolExecutor(max_workers=12) as pool:
                list(pool.map(worker, range(12)))
            s.check()


if __name__ == "__main__":
    unittest.main()
