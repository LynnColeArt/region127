"""Zig-specific process, input validation and storage tests."""
import json
import random
import socket
import subprocess
import tempfile
import time
import unittest
import http_test as api


class Safety(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.start()

    def start(self):
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            api.port = s.getsockname()[1]
        self.proc = subprocess.Popen([api.server, "-addr", f"127.0.0.1:{api.port}",
                                      "-data-dir", self.tmp.name])
        self.addCleanup(self.stop)
        for _ in range(200):
            try:
                with socket.create_connection(("127.0.0.1", api.port)):
                    return
            except OSError:
                time.sleep(.01)
        self.fail("server failed to start")

    def stop(self):
        if self.proc.poll() is None:
            self.proc.kill()
            self.proc.wait()

    def test_restart(self):
        api.aws("ddb", "CreateTable", TableName="users", KeySchema=[dict(AttributeName="id", KeyType="HASH")],
                AttributeDefinitions=[dict(AttributeName="id", AttributeType="S")])
        key = {"id": {"S": "abc"}}
        api.aws("ddb", "PutItem", TableName="users", Item=key)
        api.aws("eventbridge", "CreateEventBus", Name="bus")
        api.request("PUT", "/ephemeral")
        self.stop()
        self.start()
        self.assertEqual(api.aws("ddb", "GetItem", TableName="users", Key=key)["Item"], key)
        self.assertEqual(api.aws("eventbridge", "DescribeEventBus", Name="bus")["Name"], "bus")
        api.request("HEAD", "/ephemeral", statuses=(404,))

    def test_bad_inputs(self):
        rng = random.Random(42)
        for service, op in [("ddb", "CreateTable"), ("eventbridge", "PutRule"),
                            ("sfn", "StartExecution"), ("s3vectors", "PutVectors"),
                            ("kinesis", "GetRecords")]:
            for body in [b"[]", b"null", b'{"name":false}', b'{"a":1,"a":2}',
                         b'{"x":' + b"["*65+b"]"*65+b"}"] + [rng.randbytes(n) for n in range(64)]:
                response = api.request("POST", f"/{service}/", body, {"X-Amz-Target": op}, (400,))
                self.assertIn("__type", json.loads(response))
        api.request("GET", "/")

    def test_size_limit(self):
        with socket.create_connection(("127.0.0.1", api.port), timeout=2) as s:
            s.sendall(b"PUT /large HTTP/1.1\r\nHost: localhost\r\nContent-Length: 16777217\r\nExpect: 100-continue\r\n\r\n")
            self.assertIn(b" 413 ", s.recv(1024))
        api.request("GET", "/")

    def test_failed_conditions_do_not_overwrite(self):
        api.aws("ddb", "CreateTable", TableName="items", KeySchema=[dict(AttributeName="pk", KeyType="HASH")],
                AttributeDefinitions=[dict(AttributeName="pk", AttributeType="S")])
        key = {"pk": {"S": "abc"}}
        api.aws("ddb", "PutItem", TableName="items", Item=key)
        data = dict(TableName="items", Item=dict(key, v={"N": "1"}), ConditionExpression="attribute_not_exists(pk)")
        api.request("POST", "/ddb/", json.dumps(data), {"X-Amz-Target": "DynamoDB_20120810.PutItem"}, (400,))
        self.assertEqual(api.aws("ddb", "GetItem", TableName="items", Key=key)["Item"], key)


if __name__ == "__main__":
    unittest.main()
