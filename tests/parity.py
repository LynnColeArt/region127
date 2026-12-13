"""Run the same stateful fixtures against both binaries and compare their wire responses."""
import argparse
from collections import Counter, defaultdict
import hashlib
import json
import os
from pathlib import Path
import re
import unittest
from urllib.parse import parse_qs, urlsplit
import xml.etree.ElementTree as ET

from support import DEFAULT, ROOT, Server

# An operation must actually return a successful response in the shared tests.
REQUIRED = {
    "ddb": "CreateTable DeleteItem GetItem PutItem Query TransactGetItems TransactWriteItems UpdateItem",
    "eventbridge": """CreateEventBus DeleteEventBus DeleteRule DescribeEventBus DescribeRule DisableRule EnableRule
        ListEventBuses ListRules ListTargetsByRule PutEvents PutRule PutTargets RemoveTargets TestEventPattern""",
    "kinesis": """CreateStream DecreaseStreamRetentionPeriod DeleteStream DescribeStream DescribeStreamSummary GetRecords
        GetShardIterator IncreaseStreamRetentionPeriod ListShards ListStreams MergeShards PutRecord PutRecords
        SplitShard UpdateShardCount""",
    "sfn": """CreateStateMachine DeleteStateMachine DescribeExecution DescribeStateMachine ListExecutions
        ListStateMachines StartExecution StopExecution""",
    "lambda": "CreateFunction DeleteFunction GetFunction DownloadCode Invoke ListFunctions",
    "s3vectors": """CreateVectorBucket CreateVectorIndex DeleteVectorBucket DeleteVectorIndex DeleteVectors GetVectorBucket
        GetVectorIndex GetVectors ListVectorBuckets ListVectorIndexes ListVectors PutVectors QueryVectors SearchVectors""",
    "sqs": "CreateQueue DeleteMessage ReceiveMessage SendMessage",
    "s3": """CreateBucket HeadBucket DeleteBucket ListObjects ListObjectsV2 PutObject CopyObject GetObject
        HeadObject DeleteObject DeleteObjects GetBucketAcl PutBucketAcl PutObjectAcl GetObjectAcl GetBucketLocation GetBucketVersioning
        PutBucketVersioning GetBucketTagging PutBucketTagging DeleteBucketTagging GetObjectTagging PutObjectTagging
        DeleteObjectTagging CreateMultipartUpload UploadPart UploadPartCopy ListParts ListMultipartUploads
        CompleteMultipartUpload AbortMultipartUpload""",
}

# Port, generated identities, clocks, and opaque cursors differ by process.
# Tests assert that each returned handle can be used for subsequent calls.
VOLATILE = set("""RequestId UploadId UploadIdMarker NextUploadIdMarker ReceiptHandle MessageId CreationTime EventId
    LastModifiedTime LastModified CreationDate Initiated creationDate startDate endDate stopDate creationTime
    CreationDateTime LatestStreamLabel TableId RevisionId NextToken nextToken""".split())
HTTP_TRANSPORT = {"date", "server", "content-length", "transfer-encoding", "connection"}
UUID = re.compile(r"\b[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}\b", re.I)
TEMP_PATH = re.compile(r"/tmp/tmp[^/]+/")


def operation(method, path, body, headers):
    route = urlsplit(path)
    target = headers.get("X-Amz-Target", "")
    if target:
        return route.path.split("/")[1], target.split(".")[-1]
    if route.path.startswith("/sqs/"):
        return "sqs", parse_qs(body or "").get("Action", ["MissingAction"])[0]
    if route.path.startswith("/2015-03-31/"):
        suffix = route.path.strip("/").split("/")[2:]
        if not suffix:
            op = {"GET": "ListFunctions", "POST": "CreateFunction"}.get(method)
        elif len(suffix) == 1:
            op = {"GET": "GetFunction", "DELETE": "DeleteFunction"}.get(method)
        else:
            op = {"code": "DownloadCode", "invocations": "Invoke"}.get(suffix[-1])
        return "lambda", op or "UnknownRoute"
    q = parse_qs(route.query, keep_blank_values=True)
    if route.path == "/":
        return "s3", "ListBuckets"
    obj = "/" in route.path[1:]
    kind = "Object" if obj else "Bucket"
    for query in ("tagging", "acl", "location", "versioning", "policy", "encryption", "cors", "website",
                  "lifecycle", "logging", "replication", "requestPayment", "accelerate", "notification",
                  "analytics", "inventory", "metrics", "ownershipControls", "publicAccessBlock",
                  "intelligent-tiering", "object-lock"):
        if query in q:
            return "s3", method.title() + kind + query.title()
    if obj:
        if "uploadId" in q:
            put = "UploadPartCopy" if "x-amz-copy-source" in headers else "UploadPart"
            return "s3", {"PUT": put, "GET": "ListParts", "POST": "CompleteMultipartUpload",
                          "DELETE": "AbortMultipartUpload"}.get(method, method)
        if "uploads" in q:
            return "s3", "CreateMultipartUpload"
        if "x-amz-copy-source" in headers:
            return "s3", "CopyObject"
        return "s3", method.title() + kind
    if "uploads" in q:
        return "s3", "ListMultipartUploads"
    if "delete" in q:
        return "s3", "DeleteObjects"
    if method == "GET":
        return "s3", "ListObjectsV2" if q.get("list-type") == ["2"] else "ListObjects"
    return "s3", "CreateBucket" if method == "PUT" else method.title() + kind


def normalized(key, value, host):
    if value is None:
        return None
    if key in VOLATILE and isinstance(value, (str, int, float)):
        return "generated" if value != "" else ""
    if isinstance(value, dict):
        return {k: normalized(k, v, host) for k, v in value.items()}
    if isinstance(value, list):
        return [normalized("", item, host) for item in value]
    if isinstance(value, str):
        if key in {"input", "output", "EventPattern", "definition"}:
            try:
                return normalized("", json.loads(value), host)
            except ValueError:
                pass
        if key == "LatestStreamArn" and "/stream/" in value:
            return value.split("/stream/", 1)[0] + "/stream/time"
        return UUID.sub("uuid", TEMP_PATH.sub("/tmp/fixture/", value.replace(host, "host")))
    if isinstance(value, float):
        return int(value) if value.is_integer() else round(value, 6)
    return value


def xml_document(node, host):
    # Compare local element names and ordered repeated fields. Ignore
    # serialization order between unrelated siblings and namespace spelling.
    tag = node.tag.split("}")[-1]
    if len(node) == 0:
        return tag, normalized(tag, node.text, host)
    children = [xml_document(ch, host) for ch in node]
    if tag == "Attribute" and dict(children).get("Name") in {"SentTimestamp", "ApproximateFirstReceiveTimestamp"}:
        children = [(k, "generated" if k == "Value" and str(v).isdigit() else v) for k, v in children]
    return tag, sorted(children, key=lambda pair: pair[0])


def document(host, data):
    if not data:
        return None
    try:
        return ("json", normalized("", json.loads(data), host))
    except ValueError:
        pass
    if data.startswith(b"<"):
        try:
            return ("xml", xml_document(ET.fromstring(data), host))
        except ET.ParseError:
            pass
    return ("bytes", len(data), hashlib.sha256(data).hexdigest())


class Trace:
    def __init__(self):
        self.rows = []
        self.coverage = defaultdict(set)
        self.test = ""

    def record(self, host, method, path, body, headers, response, data):
        service, op = operation(method, path, body, {**headers, **{k.lower(): v for k, v in headers.items()}})
        if 200 <= response.status < 300:
            self.coverage[service].add(op)
        fields = []
        for key, value in response.getheaders():
            key = key.lower()
            if key in HTTP_TRANSPORT:
                continue
            if key in {"x-amzn-requestid", "last-modified"}:
                value = "generated" if value else ""
            if key == "x-amz-log-result" and response.getheader("x-amz-function-error") == "TimeoutError":
                value = "runtime-specific"
            fields.append((key, normalized(key, value, host)))
        # The custom runtime fixture includes the current request ID in
        # binary stdout. Its shared test separately checks the exact value.
        request_id = response.getheader("x-amzn-requestid")
        if service == "lambda" and request_id:
            data = data.replace(request_id.encode(), b"request-id")
        row = (self.test, service, op, method, response.status, sorted(fields), document(host, data))
        self.rows.append(json.dumps(row, sort_keys=True, ensure_ascii=False))


def run(executable, go):
    trace = Trace()

    class Results(unittest.TextTestResult):
        def startTest(self, test):
            trace.test = test.id()
            super().startTest(test)

    os.environ["SERVER"] = str(executable.resolve())
    os.environ["RUNTIME_FLAGS"] = "" if go else "-allow-local-runtimes"
    Server.observer = trace.record
    try:
        suite = unittest.defaultTestLoader.discover(str(ROOT / "tests"))
        result = unittest.TextTestRunner(resultclass=Results).run(suite)
        if not result.wasSuccessful():
            raise SystemExit("Shared HTTP contract failed")
    finally:
        Server.observer = None
    return trace


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("go", type=Path, help="path to a Flocigo binary")
    parser.add_argument("--zig", type=Path, default=DEFAULT)
    args = parser.parse_args()
    go = run(args.go, True)
    zig = run(args.zig, False)
    missed = False
    for service, required in REQUIRED.items():
        expected = set(required.split())
        missing = expected - (go.coverage[service] & zig.coverage[service])
        print(f"{service:12} {len(expected - missing):2}/{len(expected)} required operations succeeded on both")
        if missing:
            missed = True
            print("Missing", sorted(missing))
    # Parallel polls can finish in different orders. Each shared test checks
    # its own ordering invariants, and the multiset includes the test ID.
    expected, actual = Counter(go.rows), Counter(zig.rows)
    if expected != actual:
        for label, diff in (("Go only", expected - actual), ("Zig only", actual - expected)):
            print(label, sum(diff.values()))
            for line in list(diff)[:10]:
                print(line[:520])
        raise SystemExit("Response mismatch")
    if missed:
        raise SystemExit("Incomplete operation coverage")
    print(f"Matched {len(go.rows)} normalized HTTP responses per server across {len(REQUIRED)} services.")


if __name__ == "__main__":
    main()
