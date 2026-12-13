"""Pair individual HTTP requests and pin both sides of known differences.

Run this with a Flocigo executable. Unlike the shared scenarios, a case here
can require different answers. That always requires two explicit expectations.
"""
import argparse
from collections import Counter
import json
from pathlib import Path
import unittest
from urllib.parse import quote, urlencode

from parity import Trace
from support import DEFAULT, TARGETS, Server
from test_ddb import PK, TABLE, comparison, definitions, key, put, schema, spec
from test_lambda import BASE, function


class Pair(unittest.TestCase):
    stats = Counter()

    def setUp(self):
        self.go = self.enterContext(Server(self.reference, persistent=True))
        self.zig = self.enterContext(Server(self.candidate, persistent=True))
        self.maxDiff = 2000

    def request(self, method, path, body=None, headers=None, *, expected=None):
        trace = Trace()
        actual = []
        for server in (self.go, self.zig):
            response, data = server.request(method, path, body, headers, status=None)
            trace.record(server.host, method, path, body, headers or {}, response, data)
            actual.append((response.status, data))
        if expected is None:
            self.assertEqual(json.loads(trace.rows[0]), json.loads(trace.rows[1]),
                             (method, path, headers, str(body)[:200]))
            self.stats["equal"] += 1
        else:
            self.assertNotEqual(expected[0], expected[1])
            for name, (status, data), target in zip(("Go", "Zig"), actual, expected, strict=True):
                self.assertEqual((status, json.loads(data)), target, (name, path, str(body)[:200]))
            self.stats["different"] += 1
        return actual[0][1]

    def api(self, service, operation, *, expected=None, **payload):
        headers = {"X-Amz-Target": TARGETS[service] + "." + operation,
                   "Content-Type": "application/x-amz-json-1.1" if service == "kinesis" else "application/x-amz-json-1.0"}
        body = self.request("POST", f"/{service}/", json.dumps(payload).encode(), headers, expected=expected)
        return json.loads(body or b"{}")

    def test_s3(self):
        self.request("PUT", "/sample")
        for setting in ("acl", "cors", "website", "policy", "lifecycle", "logging", "replication",
                        "requestPayment", "accelerate", "notification", "analytics", "inventory", "metrics",
                        "ownershipControls", "publicAccessBlock", "intelligent-tiering", "object-lock",
                        "encryption", "versioning", "tagging", "unknown"):
            self.request("GET", "/sample?" + setting)
        source = "/sample/item"
        self.request("PUT", source, b"hello", {
            "Cache-Control": "max-age=50", "X-Amz-Meta-Test": "foo", "Content-Encoding": "text",
            "Content-Disposition": "xyz", "x-amz-storage-class": "ONEZONE_IA",
            "x-amz-website-redirect-location": "/test", "x-amz-tagging": "hello=yes"})
        for suffix in ("", "?response-cache-control=", "?response-cache-control=special&response-content-disposition=test",
                       "?partNumber=1", "?uploadId=no", "?acl", "?tagging", "?torrent", "?versionId=1"):
            self.request("GET", source + suffix)
        for name in ("test", "nonexistent/key", "sample/item", "/sample/item?versionId=2", "sample/",
                     "%2Fsample%2Fitem", "sample/foo"):
            self.request("PUT", "/sample/other", headers={"x-amz-copy-source": name})
        for header, value in (("x-amz-metadata-directive", "REPLACE"), ("x-amz-metadata-directive", "bad"),
                              ("x-amz-tagging-directive", "REPLACE"), ("x-amz-storage-class", "GLACIER")):
            self.request("PUT", "/sample/other", headers={"x-amz-copy-source": source, header: value})
            self.request("GET", "/sample/other")
            self.request("GET", "/sample/other?tagging")
        for span in ("-2", "-0", "2-4", "99-", "0-1,2-3", "9-0", "-12", "1-", "1-9999999999999999999",
                     "-", "0-4", "1 - 3", "0-0"):
            self.request("GET", source, headers={"Range": "bytes=" + span})
        for name in ("a+b", "n ä", "p/q", "p/r", "p/s/t", "💡", "_/.txt", "z&y", ">x", "%.xxx", "ß/\nü", "literal?"):
            self.request("PUT", "/sample/" + quote(name), b"test")
        for kind in ("", "list-type=2&"):
            for query in ("", "max-keys=0", "max-keys=1", "max-keys=5000", "max-keys=-1", "delimiter=/",
                          "delimiter=/&max-keys=3", "prefix=p/&delimiter=/", "prefix=p/&marker=p/q&start-after=p/q",
                          "prefix=p/&encoding-type=url&delimiter=/", "encoding-type=url", "prefix=n+&encoding-type=url",
                          "marker=p%2Fq", "start-after=p%2Fq", "continuation-token=nope", "fetch-owner=true"):
                self.request("GET", "/sample?" + kind + query)

    def test_sqs(self):
        def call(action, **fields):
            self.request("POST", "/sqs/", urlencode(dict(Action=action, **fields)),
                         {"Content-Type": "application/x-www-form-urlencoded"})

        for name in ("alpha", "alpha", "white space", "a&b", "alpha.fifo", "δυο"):
            call("CreateQueue", QueueName=name)
        for url in ("", "alpha", "http://127.0.0.1/000000000000/notcreated", "white space", "a&b",
                    "alpha.fifo", "δυνατό"):
            call("DeleteMessage", QueueUrl=url, ReceiptHandle="bad")
        attributes = [
            ("1", "String", "String", "abc"), ("1", "", "String", "def"), ("2", "Number", "String", "3"),
            ("1", "Foo", "String", "bar"), ("1", "Binary", "Binary", "/w=="), ("1", "Binary.special", "Binary", "Yw=="),
            ("2", "Binary", "Binary", "???"), ("3", "String", "String", ""), ("x", "String", "String", "bad"),
            ("0001", "String", "String", "bad"), ("1", "String", "Binary", "/w=="), ("2", "Binary", "String", "test")]
        for i, (index, kind, shape, value) in enumerate(attributes):
            base = f"MessageAttribute.{index}."
            fields = {base + "Name": "attr", base + "Value.DataType": kind, base + "Value." + shape + "Value": value}
            call("SendMessage", QueueUrl="alpha", MessageBody=f"m{i}", **fields)
            call("ReceiveMessage", QueueUrl="alpha", **{"AttributeName.1": "ApproximateReceiveCount",
                                                       "MessageAttributeName.1": "attr"})

    def test_lambda(self):
        configs = [
            {}, dict(Runtime="python3.12", Handler="hello.main", Role="arn:aws:iam::000000000000:role/lambda",
                     Publish=True, Environment={"Variables": {"A": "x", "B": "2"}}),
            dict(MemorySize=1024, Timeout=2, Architectures=["arm64"], Layers=["one", "two"], Tags={"test": "abc"}),
            dict(MemorySize=1, Timeout=-1), dict(Timeout=1001),
            dict(Handler="", Description="hello", PackageType="Zip", TracingConfig={"Mode": "Active"}),
            dict(Description="é" * 120)]
        for i, opts in enumerate(configs):
            name = f"function_{i}"
            self.request("POST", BASE, json.dumps({**function(name), **opts}))
            self.request("GET", BASE + "/" + name)
        for query in ("", "?MaxItems=2", "?MaxItems=0", "?MaxItems=500", "?MaxItems=1&Marker=bad", "?Marker=QQ==",
                      "?FunctionVersion=ALL", "?MasterRegion=us-east-1"):
            self.request("GET", BASE + query)
        path = BASE + "/function_0"
        for part in ("/", ":$LATEST", ":1", "?Qualifier=current", "/configuration", "/code", "/invocations",
                     "/versions", "/versions/2", "/unknown", "/aliases", "/policy", "/tags", "/tags/test"):
            self.request("GET", path + part)
        for qualifier in ("", "?Qualifier=$LATEST", "?Qualifier=wrong"):
            for headers in ({}, {"X-Amz-Invocation-Type": "DryRun"},
                            {"X-Amz-Invocation-Type": "RequestResponse", "X-Amz-Log-Type": "Tail"},
                            {"X-Amz-Invocation-Type": "bad"}):
                self.request("POST", path + "/invocations" + qualifier, b'{"example": true}', headers)
        for name in ("missing", "function_0", "function_0"):
            self.request("DELETE", BASE + "/" + name)
        for fields in ({}, {"FunctionName": "empty"}, {"Role": "bad", "Code": {}},
                       {"FunctionName": "bad.name", "Runtime": "floci/echo", "Code": {"ZipFile": "garbage"}}):
            self.request("POST", BASE, json.dumps(fields))

    def test_kinesis(self):
        def call(op, **data):
            return self.api("kinesis", op, **data)

        for i, count in enumerate((-3, 0, 1, 3, 4, 8, 10, 10.5)):
            name = f"stream{i}"
            call("CreateStream", StreamName=name, ShardCount=count)
            call("DescribeStream", StreamName=name, Limit=1)
        call("ListStreams", Limit=2)
        call("ListStreams", ExclusiveStartStreamName="stream4")
        name = "stream3"
        call("ListShards", StreamName=name, MaxResults=1)
        call("DescribeStream", StreamName=name, ExclusiveStartShardId="shardId-000000000000")
        for op in ("IncreaseStreamRetentionPeriod", "DecreaseStreamRetentionPeriod"):
            for hours in (0, -1, 1, 23, 24, 36, 48, 1600, 9000):
                call(op, StreamName=name, RetentionPeriodHours=hours)
                call("DescribeStream", StreamName=name)
        for entry in ({}, {"Data": "YQ=="}, {"PartitionKey": "q"}, dict(Data="🦊", PartitionKey="🍅"),
                      dict(Data="YQ==", PartitionKey="p", ExplicitHashKey="000123")):
            call("PutRecord", StreamName=name, **entry)
        for records in ([], [{}], [dict(Data="k", PartitionKey="key"), {}]):
            call("PutRecords", StreamName=name, Records=records)
        for i in range(3):
            for kind in ("TRIM_HORIZON", "", "LATEST", "AT_TIMESTAMP", "AFTER_SEQUENCE_NUMBER", "AT_SEQUENCE_NUMBER"):
                args = {"Timestamp": 100} if kind == "AT_TIMESTAMP" else {}
                result = call("GetShardIterator", StreamName=name, ShardId=f"shardId-{i:012}",
                              ShardIteratorType=kind, **args)
                if "ShardIterator" in result:
                    call("GetRecords", ShardIterator=result["ShardIterator"])
        for op in ("UpdateShardCount", "MergeShards", "SplitShard"):
            call(op, StreamName=name)
            call(op, StreamName="absent")
        call("DeleteStream", StreamName="absent")

    def test_sfn(self):
        def call(op, **data):
            return self.api("sfn", op, **data)

        finish = {"Type": "Succeed"}
        graphs = [
            {}, {"Comment": "hi"},
            dict(StartAt="X", States={"X": dict(Type="Pass", End=True, Result={"val": 1})}),
            dict(StartAt="X", States={"X": dict(Type="Pass", Next="Y"), "Y": finish}),
            dict(StartAt="Y", States={"X": dict(Type="Task", Retry=[{}], Catch=[{}], Next="Y", Parameters={}),
                                      "Y": dict(Type="Succeed", End=False)})]
        for key_name, val in (("IsNumeric", True), ("IsNumeric", False), ("NumericEquals", 1), ("Equals", 1),
                              ("IsNull", False), ("EqualsPath", "$.num")):
            choice = {"Variable": "$.n", key_name: val, "Next": "Y"}
            graphs.append(dict(StartAt="X", States={"X": dict(Type="Choice", Choices=[choice], Default="Z"),
                                                     "Y": finish, "Z": {"Type": "Fail"}}))
        for i, graph in enumerate(graphs):
            arn = call("CreateStateMachine", name=f"demo{i}", definition=json.dumps(graph),
                       roleArn="role", type="STANDARD")["stateMachineArn"]
            call("DescribeStateMachine", stateMachineArn=arn)
            execution = call("StartExecution", stateMachineArn=arn, name=f"ex{i}", input='{"n":1}')
            call("DescribeExecution", executionArn=execution["executionArn"])

    def test_events(self):
        def call(op, **data):
            return self.api("eventbridge", op, **data)

        for left, right in (("Äpfel", "äPFEL"), ("Kelvin", "kelvin"), ("café", "cafe"), ("σ", "ς"),
                            ("Straße", "STRAẞE"), ("Straße", "STRASSE"), ("é", "e\u0301")):
            call("TestEventPattern", EventPattern=json.dumps({"source": [{"equalIgnoreCase": left}]}),
                 Event=json.dumps({"source": right}))
        patterns = [
            {"exists": False}, [{"exists": False}], {"anything-but": ["yes", "ok"]},
            [{"anything-but": {"prefix": "y"}}], {"wildcard": "?es"}, {"wildcard": "y*"}, ["yes"],
            {"prefix": "y", "suffix": "s"}, None, [None], ["a", None], [], {}, [False],
            {"numeric": ["=", "0"]}, [{"anything-but": False}]]
        for pattern in patterns:
            for detail in ({}, {"x": None}, {"x": "yes"}, {"x": ["yes"]}, {"x": 0}, {"x": False}):
                call("TestEventPattern", EventPattern=json.dumps({"detail": {"x": pattern}}),
                     Event=json.dumps({"detail": detail}))
        call("CreateEventBus", Name="sampled")
        for i, rule in enumerate(("cron(0 12 * * ? *)", "rate(1 day)", "rate(2 days)", "rate(1 hour)", "rate(2 hours)",
                                  "cron(*)", "rate(0 days)", "today", "cron(1 2 3 4 5 6 7)")):
            call("PutRule", Name=f"rule-{i}", ScheduleExpression=rule)
        call("PutRule", EventPattern='{"source":["shop"]}', Name="change")
        call("PutRule", EventPattern='{"source":["test"]}', ScheduleExpression="rate(1 minute)", Name="change")
        call("PutRule", EventPattern="{}", State="enabled", Name="opt")
        call("PutRule", EventPattern="[]", Name="empty")
        call("DescribeRule", Name="change")
        for event in ({}, {"DetailType": "sampled"}, dict(Source="dev", DetailType="test", Detail="{}", EventBusName="absent"),
                      dict(Source="test", DetailType="test", Detail="[]")):
            call("PutEvents", Entries=[event])

    def test_vectors(self):
        def call(op, **data):
            return self.api("s3vectors", op, **data)

        bucket = dict(vectorBucketName="vectors")
        index = dict(bucket, indexName="main")
        call("CreateVectorBucket", **bucket)
        call("CreateVectorIndex", dimension=3, nonfilterableMetadataKeys=["note"], **index)
        names = ["1", "2", "3", "word", "file/name", "space name", "référence", "vector_0", "abc"]
        for i, name in enumerate(names):
            meta = {"tag": "test", "i": i, "note": "a", "bool": True, "list": ["a", "b"], "nested": {"val": 42}}
            call("PutVectors", vectors=[dict(key=name, data=[1, i, 3.3], metadata=meta)], **index)
        for keys in (["1", "2", "3", "2", "absent"], names[3:], ["absent"], [], ["a"] * 501):
            call("GetVectors", keys=keys, returnData=True, returnMetadata=True, **index)
        for opts in ({}, dict(returnData=True, returnMetadata=True), dict(segmentCount=2, segmentIndex=1),
                     dict(segmentCount=1), dict(segmentCount=4, segmentIndex=0), dict(segmentCount=0, segmentIndex=3),
                     dict(maxResults=0), dict(nextToken="bad")):
            call("ListVectors", **index, **opts)
        search = dict(index, queryVector={"float32": [1, 0, 2]}, topK=9, returnDistance=True, returnMetadata=True)
        filters = [
            {}, {"term": {"tag": "test"}}, {"terms": {"i": [1, 2]}}, {"prefix": {"tag": "te"}},
            {"range": {"i": {"from": 2, "to": 3}}}, {"range": {"i": {"gte": 1, "lt": 3}}},
            {"exists": {"field": "tag"}}, {"exists": {"field": "note"}},
            {"bool": {"should": [{"term": {"i": 1}}, {"term": {"i": 2}}]}},
            {"term": {"note": "a"}}, {"term": {"nested.val": 42}}, {"term": {"bool": True}},
            {"term": {"list": "b"}}, {"tag": "test"}, {"i": {"$gt": 2}}, {"foo": 1}]
        for pattern in filters:
            call("QueryVectors", filter=pattern, **search)
        for vector in ([], [1, 0, 0], [0, 0, 0], [1, 2], [1.5, 3.2, 1e-7], [1e12, 0, 5], {"wrong": [1, 0, 0]}):
            call("SearchVectors", **dict(search, queryVector=vector))
        for k in (-1, 0, 1, 31, 200, 2.5):
            call("SearchVectors", **dict(search, topK=k))
        for batch in ([], [{}], [dict(key="bad", data=[1])], [dict(key="kv", data=[1, 2, 3]), dict(key="kv", data=[2, 3, 4])],
                      [dict(key="empty", data={"float32": []})]):
            call("PutVectors", vectors=batch, **index)
        for keys in ([], ["abc", "abc", "missing"]):
            call("DeleteVectors", keys=keys, **index)
        call("DeleteVectorBucket", **bucket)

    def test_ddb(self):
        def call(op, **data):
            return self.api("ddb", op, **data)

        def failure(message, code="ValidationException", status=400):
            return status, {"__type": "com.amazonaws.dynamodb.v20120810#" + code, "message": message}

        def ok(**data):
            return 200, data

        call("CreateTable", TableName=TABLE, KeySchema=schema("pk", "sk"),
             AttributeDefinitions=definitions(pk="S", sk="N"))
        extras = dict(title={"S": "hello"}, nums={"NS": ["1", "2"]}, lst={"L": [{"N": "1"}, {"S": "x"}]},
                      nested={"M": {"label": {"S": "hi"}}}, flag={"BOOL": True})
        for i in range(1, 5):
            call("PutItem", **put(i, **extras))
        for value in ("TOTAL", "INDEXES", "NONE", "wrong"):
            call("GetItem", **spec(1, ReturnConsumedCapacity=value))
        for value in ("ALL_OLD", "ALL_NEW", "NONE", "bad"):
            call("GetItem", **spec(1, ReturnValues=value))
        for projection in ("foo", "title", "sk,pk", "pk,pk", "title, missing", "nums", "pk,sk,lst[3]"):
            call("GetItem", **spec(1, ProjectionExpression=projection))

        # Go projects only the top-level fields. Zig also returns nested maps and list elements.
        title = extras["title"]
        nested = extras["nested"]
        for expression, reference, candidate in (
            ("lst[1]", ok(), ok(Item={"lst": {"L": [{"S": "x"}]}})),
            ("nested.label", ok(), ok(Item={"nested": nested})),
            ("title, lst[0], nested.label", ok(Item={"title": title}),
             ok(Item={"title": title, "lst": {"L": [{"N": "1"}]}, "nested": nested})),
        ):
            call("GetItem", **spec(1, ProjectionExpression=expression), expected=(reference, candidate))
        for n in (1, 999):
            for capacity in ("TOTAL", "INDEXES", "NONE"):
                call("GetItem", **spec(n, ReturnConsumedCapacity=capacity))

        for op, values in (("EQ", [2]), ("NE", [1]), ("LT", [2]), ("LE", [2]), ("GT", [2]), ("GE", [2]),
                           ("BETWEEN", [2, 3]), ("BEGINS_WITH", [1]), ("EQ", []), ("OTHER", [1])):
            sort = comparison(op, *[{"N": str(x)} for x in values])
            call("Query", TableName=TABLE, KeyConditions=dict(pk=comparison("EQ", PK), sk=sort))
        args = dict(TableName=TABLE, KeyConditions=dict(pk=comparison("EQ", PK)))
        for select in ("COUNT", "ALL_ATTRIBUTES", "SPECIFIC_ATTRIBUTES", "ALL_PROJECTED_ATTRIBUTES", "bad"):
            call("Query", **args, Select=select)
        for limit in (-1, 0, 1, 2, 5):
            call("Query", **args, Limit=limit)
        for capacity in ("TOTAL", "INDEXES", "NONE"):
            call("Query", **args, ReturnConsumedCapacity=capacity)
        for n in (0, 1.5, 3, 4, 89):
            call("Query", **args, ExclusiveStartKey=key(n))
        call("Query", **args, IndexName="missing")
        call("Query", **args, ConsistentRead=True)
        call("Query", **args, ProjectionExpression="sk, title")
        for n in ("red", "1", "1.0"):
            call("GetItem", **spec(n))

        for condition in ("attribute_exists(pk)", "attribute_not_exists(pk)", "attribute_not_exists(doesnotexist)"):
            call("PutItem", **put(1, **extras), ConditionExpression=condition, ReturnValues="ALL_OLD")
        for condition in ("attribute_exists(nested.label)", "attribute_exists(lst[1])"):
            failed = failure("The conditional request failed", "ConditionalCheckFailedException")
            call("PutItem", **put(1, **extras), ConditionExpression=condition, ReturnValues="ALL_OLD",
                 expected=(failed, ok(Attributes=put(1, **extras)["Item"])))

        # The reference permits malformed non-key values in this path. Use
        # independent keys so no later read depends on a rejected attribute.
        for i, value in enumerate(({"S": ""}, {"N": "5.0"}, {"SS": []}, {"NS": ["2", "1"]}, {"L": []},
                                   {"M": {}}, {"B": "YWJj"})):
            call("PutItem", **put(100 + i, example=value))
        for i, (value, code) in enumerate([
            ({"N": "not a number"}, "InvalidNumber"), ({"NS": ["1", "1.0"]}, "InvalidAttribute"),
            ({"SS": ["a", "a"]}, "InvalidAttribute"), ({"NULL": False}, "InvalidAttribute"),
            ({"B": "invalid!"}, "InvalidCharacter"),
        ]):
            rejected = failure("One or more parameter values were invalid: " + code)
            call("PutItem", **put(200 + i, example=value), expected=(ok(), rejected))

        for mode in ("ALL_OLD", "ALL_NEW", "UPDATED_OLD", "UPDATED_NEW", "NONE", "invalid"):
            original = {"S": "original"}
            call("PutItem", **put(2, title=original))
            request = spec(2, UpdateExpression="SET title = pk", ReturnValues=mode)
            if mode == "invalid":
                call("UpdateItem", **request)
                continue
            value = PK if mode.endswith("NEW") else original
            attrs = {"title": value} if mode.startswith("UPDATED") else dict(key(2), title=value)
            expected = ok() if mode == "NONE" else ok(Attributes=attrs)
            call("UpdateItem", **request, expected=(failure('Invalid UpdateExpression: Syntax error; token: ""'), expected))
        for i in range(3):
            cause = 'com.amazonaws.dynamodb.v20120810#ValidationException: Invalid ProjectionExpression: Syntax error; token: ""'
            reference = failure(cause, "InternalServerError", 500)
            candidate = ok(Responses=[{"Item": {"Item": {"title": title}}}, {}], UnprocessedKeys=[])
            call("TransactGetItems", TransactItems=[dict(Get=spec(1, ProjectionExpression="title")), dict(Get=spec(10 + i))],
                 expected=(reference, candidate))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("go", type=Path)
    parser.add_argument("--zig", type=Path, default=DEFAULT)
    args = parser.parse_args()
    Pair.reference = args.go.resolve()
    Pair.candidate = args.zig.resolve()
    suite = unittest.defaultTestLoader.loadTestsFromTestCase(Pair)
    if not unittest.TextTestRunner(verbosity=2).run(suite).wasSuccessful():
        raise SystemExit("Edge cases failed")
    print(f"Paired {Pair.stats.total()} responses per server. {Pair.stats['equal']} matched "
          f"and {Pair.stats['different']} met separate DynamoDB expectations.")


if __name__ == "__main__":
    main()
