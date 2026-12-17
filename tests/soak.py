"""Exercise all eight services repeatedly with bounded retained state.

This optional Linux test emits server memory samples. It verifies the wire
results without imposing a host-specific resident-memory pass threshold.
"""
import argparse
import base64
from concurrent.futures import ThreadPoolExecutor
import csv
import http.client
import json
from pathlib import Path
import sys

from support import DEFAULT, TARGETS, Server
from test_lambda import BASE, function

INDEX = dict(vectorBucketName="samples", indexName="index")
SIZES = (1024, 16384, 65536, 262144)


def check(value, expected):
    if value != expected:
        raise AssertionError(f"got {str(value)[:120]}, expected {str(expected)[:120]}")


class Worker:
    def __init__(self, host):
        self.conn = http.client.HTTPConnection(host, timeout=30)
        self.requests = 0

    def send(self, method, path, body=None, headers=None, status=200):
        self.conn.request(method, path, body, headers or {})
        response = self.conn.getresponse()
        data = response.read()
        self.requests += 1
        if response.status != status:
            raise AssertionError(f"{method} {path} received {response.status}, expected {status}: {data[:300]!r}")
        return data

    def api(self, service, op, **data):
        target = "AmazonSQS" if service == "sqs" else TARGETS[service]
        version = "1.1" if service == "kinesis" else "1.0"
        raw = self.send("POST", "/" + service, json.dumps(data).encode(),
                        {"X-Amz-Target": target + "." + op, "Content-Type": "application/x-amz-json-" + version})
        return json.loads(raw or b"{}")

    def setup(self, clients):
        self.send("PUT", "/samples")
        self.api("ddb", "CreateTable", TableName="samples", KeySchema=[dict(AttributeName="pk", KeyType="HASH")],
                 AttributeDefinitions=[dict(AttributeName="pk", AttributeType="S")])
        self.api("s3vectors", "CreateVectorBucket", vectorBucketName=INDEX["vectorBucketName"])
        self.api("s3vectors", "CreateVectorIndex", **INDEX, dimension=4)
        self.send("POST", BASE, json.dumps(function("echo")).encode(), status=201)
        definition = '{"StartAt":"done","States":{"done":{"Type":"Succeed"}}}'
        machine = self.api("sfn", "CreateStateMachine", name="finish", definition=definition)["stateMachineArn"]
        queues = [self.api("sqs", "CreateQueue", QueueName=f"queue-{i}")["QueueUrl"] for i in range(clients)]
        return machine, queues

    def cycle(self, worker, serial, arn, queue):
        name = f"client-{worker}"
        marker = json.dumps([worker, serial])
        encoded = marker.encode()
        size = SIZES[(worker + serial) % len(SIZES)]
        blob = (encoded * (1 + size // len(encoded)))[:size]
        path = "/samples/" + name
        self.send("PUT", path, blob)
        check(self.send("GET", path), blob)
        self.send("DELETE", path, status=204)

        key = {"pk": {"S": name}}
        item = dict(key, marker={"S": marker})
        self.api("ddb", "PutItem", TableName="samples", Item=item)
        check(self.api("ddb", "GetItem", TableName="samples", Key=key)["Item"], item)
        self.api("ddb", "DeleteItem", TableName="samples", Key=key)

        sent = self.api("sqs", "SendMessage", QueueUrl=queue, MessageBody=marker)
        message, = self.api("sqs", "ReceiveMessage", QueueUrl=queue)["Messages"]
        check(message["Body"], marker)
        check(message["MessageId"], sent["MessageId"])
        self.api("sqs", "DeleteMessage", QueueUrl=queue, ReceiptHandle=message["ReceiptHandle"])

        coords = {"float32": [worker, serial, -serial, 1]}
        self.api("s3vectors", "PutVectors", **INDEX, vectors=[dict(key=name, data=coords)])
        vector, = self.api("s3vectors", "GetVectors", **INDEX, keys=[name], returnData=True)["vectors"]
        check(vector["data"], coords)
        self.api("s3vectors", "DeleteVectors", **INDEX, keys=[name])

        self.api("kinesis", "CreateStream", StreamName=name, ShardCount=1)
        result = self.api("kinesis", "PutRecord", StreamName=name, PartitionKey=name,
                          Data=base64.b64encode(encoded).decode())
        token = self.api("kinesis", "GetShardIterator", StreamName=name, ShardId=result["ShardId"],
                         ShardIteratorType="TRIM_HORIZON")["ShardIterator"]
        record, = self.api("kinesis", "GetRecords", ShardIterator=token)["Records"]
        check(base64.b64decode(record["Data"], validate=True), encoded)
        self.api("kinesis", "DeleteStream", StreamName=name)

        self.api("eventbridge", "PutRule", Name=name, EventPattern=json.dumps({"source": [name]}))
        rule = self.api("eventbridge", "DescribeRule", Name=name)
        check(json.loads(rule["EventPattern"]), {"source": [name]})
        self.api("eventbridge", "DeleteRule", Name=name)
        check(self.send("POST", BASE + "/echo/invocations", encoded), encoded)
        execution = self.api("sfn", "StartExecution", stateMachineArn=arn, name=name, input=json.dumps({"id": marker}))
        result = self.api("sfn", "DescribeExecution", executionArn=execution["executionArn"])
        check(json.loads(result["output"]), {"id": marker})
        return size


def batch(host, worker, start, count, arn, queue):
    client = Worker(host)
    try:
        written = sum(client.cycle(worker, i, arn, queue) for i in range(start, start + count))
        return client.requests, written
    finally:
        client.conn.close()


def sample(pid):
    lines = Path(f"/proc/{pid}/status").read_text().splitlines()
    stats = {row.split(":")[0]: int(row.split()[1]) for row in lines if row.startswith(("VmRSS:", "VmHWM:"))}
    return stats["VmRSS"], stats["VmHWM"]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--server", type=Path, default=DEFAULT)
    parser.add_argument("--clients", type=int, default=8)
    parser.add_argument("--batches", type=int, default=16)
    parser.add_argument("--cycles", type=int, default=128, help="cycles per client in each batch")
    parser.add_argument("--runtime-flags", default="",
                        help="extra server flags, e.g. -data-dir DIR to sample durable S3 bodies")
    args = parser.parse_args()
    if not 1 <= args.clients <= 64 or min(args.batches, args.cycles) <= 0 or args.batches * args.cycles > 2**24:
        parser.error("use 1..64 clients, positive counts and at most 2^24 cycles per worker")
    flags = tuple(arg for arg in args.runtime_flags.split() if arg)
    with Server(args.server, flags=flags) as server, ThreadPoolExecutor(args.clients) as pool:
        setup = Worker(server.host)
        try:
            machine, queues = setup.setup(args.clients)
        finally:
            setup.conn.close()
        writer = csv.writer(sys.stdout, lineterminator="\n")
        writer.writerow(("batch", "clients", "cycles", "requests", "blob_bytes_written", "rss_kib", "peak_rss_kib"))
        total, blobs = 0, 0
        writer.writerow((0, args.clients, 0, 0, 0, *sample(server.proc.pid)))
        for i in range(args.batches):
            jobs = [pool.submit(batch, server.host, idx, i * args.cycles, args.cycles, machine, queue)
                    for idx, queue in enumerate(queues)]
            for job in jobs:
                sent, size = job.result()
                total += sent
                blobs += size
            server.check()
            completed = (i + 1) * args.clients * args.cycles
            check(total, 23 * completed)
            writer.writerow((i + 1, args.clients, completed, total, blobs, *sample(server.proc.pid)))
            sys.stdout.flush()


if __name__ == "__main__":
    main()
