"""HTTP acceptance tests. Set SERVER to exercise another compatible executable."""
import base64
import io
import zipfile
import concurrent.futures
import http.client
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import time
import unittest
import urllib.parse
import xml.etree.ElementTree as ET

server = Path(os.getenv("SERVER", "zig-out/bin/region127")).resolve()


def setUpModule():
    global port, process, tmp
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    tmp = tempfile.TemporaryDirectory()
    process = subprocess.Popen([server, "-addr", f"127.0.0.1:{port}"], cwd=tmp.name)
    unittest.addModuleCleanup(cleanup)
    for _ in range(100):
        try:
            with socket.create_connection(("127.0.0.1", port)):
                return
        except OSError:
            time.sleep(.02)
    raise TimeoutError()


def cleanup():
    process.kill()
    process.wait()
    tmp.cleanup()


def request(method, path, body=None, headers=None, statuses=(200,)):
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    try:
        c.request(method, path, body, headers or {})
        resp = c.getresponse()
        data = resp.read()
        if resp.status not in statuses:
            raise AssertionError((method, path, resp.status, data[:250]))
        return data
    finally:
        c.close()


def aws(service, op, **fields):
    target = dict(ddb="DynamoDB_20120810", eventbridge="AWSEvents",
                  sfn="AWSStepFunctions", kinesis="Kinesis_20131202", s3vectors="S3Vectors")[service]
    headers = {"X-Amz-Target": target + "." + op, "Content-Type":
               "application/x-amz-json-1.1" if service == "kinesis" else "application/x-amz-json-1.0"}
    return json.loads(request("POST", "/" + service + "/", json.dumps(fields), headers) or "{}")


def sqs(action, **fields):
    return ET.fromstring(request("POST", "/sqs/", urllib.parse.urlencode(dict(Action=action, **fields)),
                                    {"Content-Type": "application/x-www-form-urlencoded"}))


class API(unittest.TestCase):
    def test_s3(self):
        request("PUT", "/sample")
        path = "/sample/a%26b/x"
        data = bytes(range(256)) * 100
        request("PUT", path, data)
        self.assertEqual(request("GET", path), data)
        self.assertEqual(request("HEAD", path), b"")
        listing = ET.fromstring(request("GET", "/sample?list-type=2&prefix=a"))
        self.assertEqual(listing.findtext(".//{*}Key"), "a&b/x")
        request("DELETE", path, statuses=(204,))
        request("GET", path, statuses=(404,))
        request("DELETE", "/sample", statuses=(204,))

    def test_threads(self):
        request("PUT", "/parallel")
        payloads = [bytes([i]) * (32000+i) for i in range(12)]

        def worker(data):
            for _ in range(12):
                request("PUT", "/parallel/shared", data)
                self.assertIn(request("GET", "/parallel/shared"), payloads)

        with concurrent.futures.ThreadPoolExecutor(12) as pool:
            list(pool.map(worker, payloads))

    def test_ddb(self):
        schema = [{"AttributeName": name, "KeyType": kind} for name, kind in [("pk", "HASH"), ("sk", "RANGE")]]
        aws("ddb", "CreateTable", TableName="people", KeySchema=schema, BillingMode="PAY_PER_REQUEST",
            AttributeDefinitions=[dict(AttributeName=k, AttributeType="S") for k in ("pk", "sk")])
        key = {"pk": {"S": "user"}, "sk": {"S": "sub"}}
        item = dict(key, title={"S": "alice"})
        aws("ddb", "PutItem", TableName="people", Item=item)
        self.assertEqual(aws("ddb", "GetItem", TableName="people", Key=key)["Item"], item)
        aws("ddb", "DeleteItem", TableName="people", Key=key)
        self.assertNotIn("Item", aws("ddb", "GetItem", TableName="people", Key=key))

    def test_update(self):
        key = {"pk": {"S": "user"}}
        aws("ddb", "CreateTable", TableName="updates", KeySchema=[dict(AttributeName="pk", KeyType="HASH")],
            BillingMode="PAY_PER_REQUEST", AttributeDefinitions=[dict(AttributeName="pk", AttributeType="S")])
        updated = aws("ddb", "UpdateItem", TableName="updates", Key=key, UpdateExpression="SET title = :t",
                      ExpressionAttributeValues={":t": {"S": "bob"}},
                      ReturnValues="ALL_NEW")
        self.assertEqual(updated["Attributes"]["title"]["S"], "bob")

    def test_ranges(self):
        request("PUT", "/ranges")
        request("PUT", "/ranges/a", b"0123456789")
        request("PUT", "/ranges/b", headers={"x-amz-copy-source": "/ranges/a"})
        self.assertEqual(request("GET", "/ranges/b", headers={"Range": "bytes=2-5"}, statuses=(206,)), b"2345")
        request("GET", "/ranges/a", headers={"Range": "bytes=100-"}, statuses=(416,))

    def test_multipart(self):
        import hashlib
        request("PUT", "/uploads")
        path = "/uploads/blob"
        root = ET.fromstring(request("POST", path + "?uploads", b""))
        url = path + "?uploadId=" + root.findtext(".//{*}UploadId")
        request("PUT", url + "&partNumber=1", b"abc")
        parts = ET.fromstring(request("GET", url))
        tag = parts.findtext(".//{*}ETag")
        self.assertEqual(tag.strip('"'), hashlib.md5(b"abc").hexdigest())
        doc = f"<CompleteMultipartUpload><Part><PartNumber>1</PartNumber><ETag>{tag}</ETag></Part></CompleteMultipartUpload>"
        request("POST", url, doc)
        self.assertEqual(request("GET", path), b"abc")

    def test_invocations(self):
        base = "/2015-03-31/functions"
        archive = io.BytesIO()
        with zipfile.ZipFile(archive, "w") as z:
            z.writestr("main.py", "pass")
        code = base64.b64encode(archive.getvalue()).decode()
        request("POST", base, json.dumps(dict(FunctionName="modes", Runtime="floci/echo",
                Handler="main.handler", Code={"ZipFile": code})), statuses=(200, 201))
        for mode, status in [("Event", 202), ("DryRun", 204)]:
            request("POST", base+"/modes/invocations", "{}", {"X-Amz-Invocation-Type": mode}, (status,))

    def test_queue(self):
        url = sqs("CreateQueue", QueueName="orders").findtext(".//{*}QueueUrl")
        self.assertTrue(url)
        sqs("SendMessage", QueueUrl=url, MessageBody="x & y+z")
        msg = sqs("ReceiveMessage", QueueUrl=url)
        self.assertEqual(msg.findtext(".//{*}Body"), "x & y+z")
        sqs("DeleteMessage", QueueUrl=url, ReceiptHandle=msg.findtext(".//{*}ReceiptHandle"))
        self.assertIsNone(sqs("ReceiveMessage", QueueUrl=url).find(".//{*}Message"))

    def test_lambda(self):
        base = "/2015-03-31/functions"
        archive = io.BytesIO()
        with zipfile.ZipFile(archive, "w") as z:
            z.writestr("main.py", "pass")
        code = base64.b64encode(archive.getvalue()).decode()
        request("POST", base, json.dumps(dict(FunctionName="echo", Runtime="floci/echo",
                Handler="main.handler", Code={"ZipFile": code})), statuses=(200, 201))
        self.assertEqual(request("POST", base+"/echo/invocations", b'{"n":3}'), b'{"n":3}')
        request("DELETE", base+"/echo", statuses=(204,))

    def test_events(self):
        aws("eventbridge", "CreateEventBus", Name="orders")
        rule = dict(Name="sale", EventBusName="orders")
        aws("eventbridge", "PutRule", EventPattern='{"source":["app"]}', **rule)
        aws("eventbridge", "DisableRule", **rule)
        self.assertEqual(aws("eventbridge", "DescribeRule", **rule)["State"], "DISABLED")
        aws("eventbridge", "DeleteRule", **rule)
        aws("eventbridge", "DeleteEventBus", Name="orders")

    def test_stream(self):
        aws("kinesis", "CreateStream", StreamName="events", ShardCount=1)
        rec = aws("kinesis", "PutRecord", StreamName="events", PartitionKey="a", Data="YWJj")
        it = aws("kinesis", "GetShardIterator", StreamName="events", ShardId=rec["ShardId"],
                 ShardIteratorType="TRIM_HORIZON")
        out = aws("kinesis", "GetRecords", ShardIterator=it["ShardIterator"])
        self.assertEqual(out["Records"][0]["Data"], "WVdKag==")
        self.assertFalse(aws("kinesis", "GetRecords", ShardIterator=out["ShardIterator"])["Records"])

    def test_states(self):
        doc = {"StartAt": "ok", "States": {"ok": {"Type": "Succeed"}}}
        machine = aws("sfn", "CreateStateMachine", name="success", definition=json.dumps(doc),
                      roleArn="arn:aws:iam::123456789012:role/test")
        ex = aws("sfn", "StartExecution", stateMachineArn=machine["stateMachineArn"], input="{}")
        self.assertEqual(aws("sfn", "DescribeExecution", executionArn=ex["executionArn"])["status"], "SUCCEEDED")

    def test_vectors(self):
        aws("s3vectors", "CreateVectorBucket", vectorBucketName="embeddings")
        index = dict(vectorBucketName="embeddings", indexName="test-index")
        aws("s3vectors", "CreateVectorIndex", dimension=2, distanceMetric="cosine", dataType="float32", **index)
        aws("s3vectors", "PutVectors", vectors=[dict(key="a", data={"float32": [1, 0]}),
                                                dict(key="b", data={"float32": [0, 1]})], **index)
        res = aws("s3vectors", "SearchVectors", topK=1, queryVector={"float32": [0, 1]}, **index)
        self.assertEqual(res["vectors"][0]["key"], "b")

    def test_malformed(self):
        for payload in [b"{", b"[]", b'{"TableName":3}', b"null", b"["*2000+b"]"*2000]:
            request("POST", "/ddb/", payload, {"X-Amz-Target": "DynamoDB_20120810.PutItem"},
                    statuses=(400,))
        request("GET", "/missing-bucket", statuses=(404,))


if __name__ == "__main__":
    unittest.main()
