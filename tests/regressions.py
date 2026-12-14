"""Checks for deliberate corrections to edge cases in the Go server."""
from pathlib import Path
from support import Case, requires_local_runtimes


class Regressions(Case):
    def test_sdk_pass_and_typed_choices(self):
        import json

        def call(operation, **data):
            return self.server.api("sfn", operation, data, path="/sfn")

        for i, condition in enumerate([{"IsNumeric": True}, {"NumericEquals": 1}, {"IsString": False}]):
            graph = dict(StartAt="choice", States={
                "choice": dict(Type="Choice", Choices=[dict(Variable="$.n", Next="pass", **condition)],
                               Default="failure"),
                "pass": dict(Type="Pass", Result={"copied": True}, Next="done"),
                "done": dict(Type="Succeed"), "failure": dict(Type="Fail")})
            arn = call("CreateStateMachine", name=f"machine{i}", definition=json.dumps(graph))["stateMachineArn"]
            self.assertEqual(json.loads(call("DescribeStateMachine", stateMachineArn=arn)["definition"]), graph)
            started = call("StartExecution", stateMachineArn=arn, name="same-name", input='{"n":1}')
            result = call("DescribeExecution", executionArn=started["executionArn"])
            self.assertEqual(result["status"], "SUCCEEDED")
            self.assertEqual(json.loads(result["output"]), {"copied": True})

    def test_vector_page_boundaries(self):
        self.service = "s3vectors"
        for name in ("aaa", "bbb", "ccc"):
            self.call("CreateVectorBucket", vectorBucketName=name)
        cursor = {}
        names = []
        for _ in range(3):
            result = self.call("ListVectorBuckets", maxResults=1, **cursor)
            names += [item["vectorBucketName"] for item in result["vectorBuckets"]]
            if "nextToken" not in result:
                break
            cursor = {"nextToken": result["nextToken"]}
        self.assertEqual(names, ["aaa", "bbb", "ccc"])
        self.assertNotIn("nextToken", result)

    def test_failed_snapshot_rolls_back(self):
        self.service = "eventbridge"
        target = Path(self.server.tmp.name) / "region127-v1.json"
        target.mkdir()
        self.request("POST", "/eventbridge/", b'{"Name":"failed"}',
                     {"X-Amz-Target": "AWSEvents.CreateEventBus"}, 500)
        target.rmdir()
        self.fault("DescribeEventBus", "ResourceNotFoundException", Name="failed")
        self.call("CreateEventBus", Name="failed")
        self.assertTrue(target.is_file())

    def test_event_routes_to_local_queue(self):
        import json
        self.service = "eventbridge"
        url = self.server.sqs("CreateQueue", QueueName="work").findtext(".//QueueUrl")
        self.call("PutRule", Name="test", EventPattern='{"source":["app"],"detail":{"n":[{"numeric":[">",2]}]}}')
        dest = "arn:aws:sqs:us-east-1:000000000000:work"
        transform = {"InputPathsMap": {"n": "$.detail.n", "who": "$.detail.items[0]"},
                     "InputTemplate": '{"who":"<who>","n":<n>}'}
        result = self.call("PutTargets", Rule="test", Targets=[
            dict(Id="envelope", Arn=dest), dict(Id="literal", Arn=dest, Input='{"constant":true}'),
            dict(Id="path", Arn=dest, InputPath="$.detail.items"), dict(Id="template", Arn=dest, InputTransformer=transform)])
        self.assertEqual(result["FailedEntryCount"], 0)
        entry = dict(Source="app", DetailType="test", Detail='{"n":4,"items":["one","two"]}', Time=0)
        res = self.call("PutEvents", Entries=[dict(entry, Source="other"), entry])
        self.call("DisableRule", Name="test")
        self.call("PutEvents", Entries=[entry])
        doc = self.server.sqs("ReceiveMessage", MaxNumberOfMessages=10, QueueUrl=url)
        values = [json.loads(node.text) for node in doc.findall(".//Body")]
        self.assertEqual(values[0]["id"], res["Entries"][1]["EventId"])
        self.assertEqual(values[0]["time"], "1970-01-01T00:00:00Z")
        self.assertEqual(values[1:], [{"constant": True}, ["one", "two"], {"who": "one", "n": 4}])


class DynamoDBCorrections(Case):
    service = "ddb"

    def setUp(self):
        super().setUp()
        from test_ddb import schema, definitions, TABLE
        self.call("CreateTable", TableName=TABLE, AttributeDefinitions=definitions(pk="S", sk="N"),
                  KeySchema=schema("pk", "sk"))

    def test_nested_condition_projection_and_attribute_copy(self):
        from test_ddb import put, spec, PK
        nested = {"M": {"label": {"S": "keep"}, "unselected": {"BOOL": True}}}
        items = {"L": [{"N": "1"}, {"S": "value"}]}
        original = put(1, nested=nested, lst=items, title={"S": "hello"})
        self.call("PutItem", **original)
        self.call("PutItem", **original, ConditionExpression="attribute_exists(nested.label) AND attribute_exists(lst[1])")
        chosen = self.call("GetItem", **spec(1, ProjectionExpression="lst[1],nested.label"))["Item"]
        self.assertEqual(chosen, {"lst": {"L": [{"S": "value"}]}, "nested": {"M": {"label": {"S": "keep"}}}})
        for rv in ("ALL_NEW", "ALL_OLD", "UPDATED_NEW", "UPDATED_OLD", "NONE"):
            self.call("PutItem", **original)
            result = self.call("UpdateItem", **spec(1, UpdateExpression="SET title = pk", ReturnValues=rv))
            new_title = PK if rv.endswith("NEW") else original["Item"]["title"]
            expected = {"title": new_title} if rv.startswith("UPDATED") else dict(original["Item"], title=new_title)
            self.assertEqual(result, {} if rv == "NONE" else {"Attributes": expected})
        transaction = self.call("TransactGetItems", TransactItems=[dict(Get=spec(1, ProjectionExpression="title")),
                                                                    dict(Get=spec(9))])
        self.assertEqual(transaction["Responses"], [{"Item": {"Item": {"title": PK}}}, {}])

    def test_malformed_nonkey_attributes_cannot_overwrite_data(self):
        from test_ddb import put, spec
        original = put(1, value={"S": "original"})
        self.call("PutItem", **original)
        invalid = [{"N": "not a number"}, {"NS": ["1", "1.0"]}, {"SS": ["a", "a"]},
                   {"NULL": False}, {"B": "invalid!"}]
        for bad in invalid:
            self.fault("PutItem", "ValidationException", **put(1, value=bad))
            self.assertEqual(self.call("GetItem", **spec(1)), {"Item": original["Item"]})

    def test_transaction_sdk_shape_and_rollback(self):
        from test_ddb import put, spec
        first = dict(Put=put(1, title={"S": "one"}))
        self.fault("TransactWriteItems", "ValidationException", TransactItems=[first, first])
        self.assertEqual(self.call("GetItem", **spec(1)), {})
        self.call("TransactWriteItems", TransactItems=[first])
        result = self.server.api("ddb", "TransactGetItems", {"TransactItems": [
            dict(Get=spec(1, ProjectionExpression="title")), dict(Get=spec(2)), dict(Get=spec(3))]}, path="/ddb")
        self.assertEqual(result["Responses"], [{"Item": {"title": {"S": "one"}}}, {}, {}])
        # A late invalid update must not allow an earlier successful write to persist.
        self.fault("TransactWriteItems", "TransactionCanceledException", TransactItems=[
            dict(Delete=spec(1)), dict(Update=spec(2, UpdateExpression="REMOVE pk"))])
        self.server.stop()
        self.server.start()
        self.assertEqual(self.call("GetItem", **spec(1))["Item"], first["Put"]["Item"])
        self.assertEqual(self.call("GetItem", **spec(2)), {})

    def test_atomic_counters_and_conditions(self):
        from test_ddb import spec, put
        from concurrent.futures import ThreadPoolExecutor
        original = put(1, n={"N": "9007199254740992"})
        self.call("PutItem", **original)
        def add(_):
            return self.call("UpdateItem", **spec(1), UpdateExpression="ADD #num :inc",
                             ConditionExpression="attribute_exists(pk) AND #num >= :zero",
                             ExpressionAttributeNames={"#num": "n"},
                             ExpressionAttributeValues={":inc": {"N": "0.1"}, ":zero": {"N": "0"}},
                             ReturnValues="UPDATED_NEW")["Attributes"]["n"]["N"]
        with ThreadPoolExecutor(8) as pool:
            values = list(pool.map(add, range(40)))
        self.assertEqual(len(set(values)), 40)
        self.assertEqual(self.call("GetItem", **spec(1))["Item"]["n"]["N"], "9007199254740996")
        err = self.fault("DeleteItem", "ConditionalCheckFailedException", **spec(1),
                         ConditionExpression="n < :zero", ExpressionAttributeValues={":zero": {"N": "0"}},
                         ReturnValuesOnConditionCheckFailure="ALL_OLD")
        self.assertEqual(err["Item"]["n"]["N"], "9007199254740996")

    def test_exact_sorted_pages_preserve_requested_values(self):
        from test_ddb import TABLE, PK, comparison, put
        values = ["-1e125", "-0.000001", "0", "1e-130", "1.00", "1.00000000000000001",
                  "9007199254740992", "9007199254740993", "9.99e125"]
        docs = [put(n, title={"S": 'escaped "quote" with 雪'}, data={"L": [{"N": n}]}) for n in values]
        for req in reversed(docs):
            self.call("PutItem", **req)
        for forward in (True, False):
            rows = []
            opts = dict(TableName=TABLE, KeyConditions=dict(pk=comparison("EQ", PK)),
                        ScanIndexForward=forward, Limit=2)
            for _ in range(len(docs)):
                page = self.call("Query", **opts)
                rows.extend(page["Items"])
                if "LastEvaluatedKey" not in page:
                    break
                self.assertEqual(page["LastEvaluatedKey"]["sk"], rows[-1]["sk"])
                opts["ExclusiveStartKey"] = page["LastEvaluatedKey"]
            expected = [req["Item"] for req in docs]
            self.assertEqual(rows, expected if forward else expected[::-1])

    def test_document_updates(self):
        from test_ddb import spec, put
        self.call("PutItem", **put(1, profile={"M": {"name": {"S": "old"}}}, tags={"SS": ["x", "y"]},
                                  count={"N": "10"}, stale={"NULL": True}))
        updated = self.call("UpdateItem", **spec(1),
                            UpdateExpression="SET #p.name = :name, tasks = list_append(if_not_exists(tasks, :empty), :new), "
                                             "count = count - :inc REMOVE stale DELETE tags :remove",
                            ConditionExpression="contains(tags, :tag) AND size(tags) BETWEEN :inc AND :max",
                            ExpressionAttributeNames={"#p": "profile"}, ReturnValues="ALL_NEW",
                            ExpressionAttributeValues={":name": {"S": "new"}, ":empty": {"L": []},
                                                       ":new": {"L": [{"S": "read"}]}, ":inc": {"N": "1"},
                                                       ":tag": {"S": "x"}, ":remove": {"SS": ["x"]}, ":max": {"N": "3"}})
        self.assertEqual(updated["Attributes"], put(1, profile={"M": {"name": {"S": "new"}}}, tags={"SS": ["y"]},
                                                    tasks={"L": [{"S": "read"}]}, count={"N": "9"})["Item"])
        self.fault("UpdateItem", "ValidationException", **spec(1), UpdateExpression="REMOVE tasks, tasks[0]")
        self.fault("UpdateItem", "ValidationException", **spec(1), UpdateExpression="REMOVE pk")
        self.assertEqual(self.call("GetItem", **spec(1), ProjectionExpression="profile.name,tasks[0]")["Item"],
                         {k: updated["Attributes"][k] for k in ("profile", "tasks")})

    def test_expression_query_and_table_lifecycle(self):
        from test_ddb import TABLE, put, PK
        for n in (2, 4, 6):
            self.call("PutItem", **put(n, label={"S": "even"}))
        req = dict(TableName=TABLE, KeyConditionExpression="pk=:p AND sk BETWEEN :low AND :high",
                   FilterExpression="begins_with(label, :prefix)",
                   ExpressionAttributeValues={":p": PK, ":low": {"N": "2"}, ":high": {"N": "4"}, ":prefix": {"S": "ev"}})
        self.assertEqual(self.call("Query", **req)["Count"], 2)
        self.assertEqual(self.call("ListTables")["TableNames"], [TABLE])
        self.assertEqual(self.call("DescribeTable", TableName=TABLE)["Table"]["ItemCount"], 3)
        self.assertEqual(self.call("Scan", TableName=TABLE, Select="COUNT")["Count"], 3)
        self.call("DeleteTable", TableName=TABLE)
        self.assertEqual(self.call("ListTables")["TableNames"], [])
        self.fault("DescribeTable", "ResourceNotFoundException", TableName=TABLE)


class S3Corrections(Case):
    def test_reject_bad_framing_and_xml_without_modifying_data(self):
        self.request("PUT", "/samples")
        self.request("PUT", "/samples/file", b"original")
        for bad in (b"2\r\nxx\r\n", b"0\r\n\r\ntrailing", b"1000000\r\nbytes"):
            self.request("PUT", "/samples/file", bad, {"Content-Encoding": "aws-chunked"}, 400)
        self.request("POST", "/samples?delete",
                     b"<Delete><Object><Key>file</Key></Object><Object><Key>&bad;</Key></Object></Delete>", status=400)
        self.assertEqual(self.request("GET", "/samples/file")[1], b"original")
        self.request("GET", "/samples/file?response-content-type=text/plain%0d%0ax-new:foo", status=400)
        self.request("PUT", "/samples/file", b"raw", {"Content-Encoding": "custom"})
        self.assertEqual(self.request("GET", "/samples/file")[0].getheader("Content-Encoding"), "custom")

    def test_upload_is_scoped_to_key(self):
        from xml.etree import ElementTree as ET
        self.request("PUT", "/uploads")
        _, raw = self.request("POST", "/uploads/name?uploads")
        upload = ET.fromstring(raw).findtext(".//{*}UploadId")
        self.request("DELETE", "/uploads/other?uploadId=" + upload, status=404)
        self.request("GET", "/uploads/name?uploadId=" + upload)


class LambdaSafety(Case):
    def test_runtime_requires_opt_in(self):
        from test_lambda import function, package, create, BASE
        create(self.server, function("safe", package("echo hello"), runtime="provided.al2"))
        for mode in ("RequestResponse", "Event"):
            h, _ = self.request("POST", BASE + "/safe/invocations", b"{}", {"X-Amz-Invocation-Type": mode}, 403)
            self.assertEqual(h.getheader("x-amzn-errortype"), "AccessDeniedException")

    def test_unsafe_and_corrupted_archives(self):
        import json
        import struct
        from test_lambda import BASE, function, package
        archives = [package("echo no", filename=name) for name in
                    ("../member", "/member", "a/../../member", "a\\member", "C:/member")]
        original = package("echo ok", compress=False)
        archives.extend((original.replace(b"echo ok", b"echo no"), original[:-1], original[:44]))
        pos = original.index(b"PK\x01\x02")
        for offset, value in ((24, 0xffffffff), (42, 0xfffffffe), (38, 0o120755 << 16)):
            raw = bytearray(original)
            struct.pack_into("<I", raw, pos + offset, value)
            archives.append(raw)
        for raw in archives:
            self.request("POST", BASE, json.dumps(function("bad", raw, runtime="provided.al2")), status=400)
        self.assertEqual(json.loads(self.request("GET", BASE)[1])["Functions"], [])

    @requires_local_runtimes
    def test_delete_during_invocation_and_cleanup(self):
        import time
        from concurrent.futures import ThreadPoolExecutor
        from test_lambda import function, package, create, BASE, poll_file
        from support import Server
        server = self.enterContext(Server(flags=["-allow-local-runtimes"]))
        temp = Path(server.tmp.name)
        started = temp / "started"
        script = ('echo ready > "$START"\nsleep 0.2\ncat data/info\ncat')
        create(server, function("slow", package(script), runtime="provided.al2",
                                Environment={"Variables": {"START": str(started)}}))
        path = BASE + "/slow"
        with ThreadPoolExecutor(1) as pool:
            result = pool.submit(server.request, "POST", path + "/invocations", b"still running")
            self.assertEqual(poll_file(started), "ready\n")
            server.request("DELETE", path, status=204)
            server.request("GET", path, status=404)
            self.assertFalse(result.done(), "the process held the store mutex while running")
            self.assertEqual(result.result()[1], b"fixturestill running")
        self.assertFalse(list(temp.glob("region127-*")))
        done = temp / "done"
        create(server, function("asyncFn", package('sleep 0.15\ncat > "$OUTPUT"'), runtime="provided.al2",
                                Environment={"Variables": {"OUTPUT": str(done)}}))
        path = BASE + "/asyncFn"
        server.request("POST", path + "/invocations", b"event", {"x-amz-invocation-type": "Event"}, 202)
        server.request("DELETE", path, status=204)
        self.assertEqual(poll_file(done), "event")
        for _ in range(100):
            if not list(temp.glob("region127-*")):
                break
            time.sleep(.01)
        self.assertFalse(list(temp.glob("region127-*")))

    @requires_local_runtimes
    def test_early_pipe_close_cannot_bypass_timeout(self):
        from test_lambda import function, package, create, BASE
        from support import Server
        server = self.enterContext(Server(flags=["-allow-local-runtimes"]))
        script = "exec 1>&- 2>&-\nexec sleep 5"
        create(server, function("sleep", package(script), runtime="provided.al2", Timeout=1))
        h, _ = server.request("POST", BASE + "/sleep/invocations", b"", timeout=3)
        self.assertEqual(h.getheader("x-amz-function-error"), "TimeoutError")
        self.assertFalse(list(Path(server.tmp.name).glob("region127-*")))
