"""Exercise a single client workflow spanning all eight Flocigo services."""
import base64
import hashlib
import json
import os
from random import Random
from xml.etree import ElementTree as ET

from support import Case
from test_ddb import PK, TABLE, comparison, definitions, key, put, schema, spec
from test_lambda import BASE, create, function


class Gallery(Case):
    def test_publish_then_restart(self):
        # Use the same name in every service so that this also checks isolation.
        svc = self.server
        name = "gallery"
        rule = dict(EventBusName=name, Name=name)
        match = json.dumps({"source": ["art"], "detail": {"kind": ["print"]}})
        vector = dict(vectorBucketName=name, indexName=name)
        svc.request("PUT", "/" + name)
        svc.api("ddb", "CreateTable", dict(TableName=name, KeySchema=[dict(AttributeName="pk", KeyType="HASH")],
                                          AttributeDefinitions=[dict(AttributeName="pk", AttributeType="S")]))
        svc.api("eventbridge", "CreateEventBus", dict(Name=name))
        svc.api("eventbridge", "PutRule", dict(rule, EventPattern=match))
        queue = svc.sqs("CreateQueue", QueueName=name).findtext(".//QueueUrl")
        create(svc, function(name))
        definition = json.dumps({"StartAt": "Done", "States": {"Done": {"Type": "Succeed"}}})
        machine = svc.api("sfn", "CreateStateMachine", dict(name=name, definition=definition))["stateMachineArn"]
        svc.api("kinesis", "CreateStream", dict(StreamName=name, ShardCount=1))
        svc.api("s3vectors", "CreateVectorBucket", dict(vectorBucketName=name))
        svc.api("s3vectors", "CreateVectorIndex", dict(vector, dimension=2, distanceMetric="euclidean"))

        key = "prints/forest.bin"
        content = bytes(range(256)) * 4
        path = f"/{name}/{key}"
        svc.request("PUT", path, content)
        job = dict(key=key, kind="print", title="Trees & ferns", digest=hashlib.sha256(content).hexdigest())
        event = json.dumps({"source": "art", "detail": job})
        rule_body = svc.api("eventbridge", "DescribeRule", rule)
        decision = svc.api("eventbridge", "TestEventPattern",
                           dict(EventPattern=rule_body["EventPattern"], Event=event))
        self.assertTrue(decision["Event"])
        result = svc.api("eventbridge", "PutEvents", dict(Entries=[
            dict(Source="art", DetailType="submitted", Detail=json.dumps(job), EventBusName=name)]))
        self.assertEqual(result["FailedEntryCount"], 0)

        # The application relays matching events to the queue. Neither a
        # target dispatcher nor a separate service is needed for this flow.
        sent = svc.sqs("SendMessage", QueueUrl=queue, MessageBody=json.dumps(job))
        message, = svc.sqs("ReceiveMessage", QueueUrl=queue).findall(".//Message")
        self.assertEqual(sent.findtext(".//MessageId"), message.findtext("MessageId"))
        _, echoed = svc.request("POST", f"{BASE}/{name}/invocations", message.findtext("Body").encode())
        self.assertEqual(json.loads(echoed), job)
        execution = svc.api("sfn", "StartExecution", dict(stateMachineArn=machine, name="publish", input=echoed.decode()))
        done = svc.api("sfn", "DescribeExecution", dict(executionArn=execution["executionArn"]))
        self.assertEqual(done["status"], "SUCCEEDED")
        completed = json.loads(done["output"])
        self.assertEqual(completed, job)
        # Step Functions returns a JSON document. Its field order and escaping
        # may differ. Give Kinesis the same bytes on both servers and require
        # the exact original payload on read, including whitespace.
        wire = json.dumps(completed, sort_keys=True)
        record = svc.api("kinesis", "PutRecord", dict(StreamName=name, PartitionKey=name, Data=wire))
        cursor = svc.api("kinesis", "GetShardIterator", dict(StreamName=name, ShardId=record["ShardId"],
                                                              ShardIteratorType="TRIM_HORIZON"))
        entry, = svc.api("kinesis", "GetRecords", cursor)["Records"]
        self.assertEqual(entry["SequenceNumber"], record["SequenceNumber"])
        returned = base64.b64decode(entry["Data"], validate=True)
        self.assertEqual(returned, wire.encode())
        published = json.loads(returned)
        self.assertEqual(published, job)
        primary = {"pk": {"S": published["key"]}}
        row = dict(primary, digest={"S": published["digest"]}, title={"S": published["title"]})
        svc.api("ddb", "PutItem", dict(TableName=name, Item=row, ConditionExpression="attribute_not_exists(pk)"))
        svc.api("s3vectors", "PutVectors", dict(vector, vectors=[
            dict(key=published["key"], data=[1, 2]), dict(key="other", data=[4, -2])]))
        hits = svc.api("s3vectors", "SearchVectors", dict(vector, queryVector=[1, 2], topK=1))
        target = hits["vectors"][0]["key"]
        self.assertEqual(target, key)
        read = dict(TableName=name, Key={"pk": {"S": target}})
        item = svc.api("ddb", "GetItem", read)["Item"]
        self.assertEqual(item, row)
        _, downloaded = svc.request("GET", "/" + name + "/" + item["pk"]["S"])
        self.assertEqual(hashlib.sha256(downloaded).hexdigest(), item["digest"]["S"])
        svc.sqs("DeleteMessage", QueueUrl=queue, ReceiptHandle=message.findtext("ReceiptHandle"))
        self.assertFalse(svc.sqs("ReceiveMessage", QueueUrl=queue).findall(".//Message"))

        svc.stop()
        svc.start()
        self.assertEqual(svc.api("ddb", "GetItem", read)["Item"], row)
        self.assertEqual(svc.api("eventbridge", "DescribeRule", rule), rule_body)
        # The SQS queue is volatile on both servers.
        svc.sqs("ReceiveMessage", QueueUrl=name, error="AWS.SimpleQueueService.NonExistentQueue")
        if os.environ.get("REGION127_PARITY"):
            # Flocigo keeps S3 objects in memory. The restart rows for durable
            # S3 run in the Zig-only suites; parity omits them on both legs.
            self.skipTest("durable S3 is Zig-only")
        _, downloaded = svc.request("GET", path)
        self.assertEqual(downloaded, content)
        self.assertEqual(
            hashlib.sha256(downloaded).hexdigest(),
            svc.api("ddb", "GetItem", read)["Item"]["digest"]["S"])
        svc.request("GET", f"{BASE}/{name}", status=404)
        self.assertFalse(svc.api("sfn", "ListStateMachines")["stateMachines"])
        self.assertFalse(svc.api("kinesis", "ListStreams")["StreamNames"])
        svc.api("s3vectors", "GetVectorBucket", dict(vectorBucketName=name), status=404,
                error="ResourceNotFoundException")

    def test_catalog_matches_objects_during_replacements_and_deletes(self):
        # Keep an independent model. S3 must enumerate keys lexicographically,
        # while DynamoDB orders the very same identifiers as signed decimals.
        svc = self.server
        rng = Random(957)
        model = {}
        svc.request("PUT", "/records")
        svc.api("ddb", "CreateTable", dict(TableName=TABLE, KeySchema=schema("pk", "sk"),
                                           AttributeDefinitions=definitions(pk="S", sk="N")))

        def check_catalog(reverse):
            _, xml = svc.request("GET", "/records?list-type=2")
            objects = ET.fromstring(xml).findall("{*}Contents")
            self.assertEqual([(o.findtext("{*}Key"), int(o.findtext("{*}Size"))) for o in objects],
                             sorted((str(k), len(blob)) for k, (blob, _) in model.items()))
            # Follow each returned key to check that deletions and updates
            # leave no duplicates, stale rows or gaps between pages.
            query = dict(TableName=TABLE, KeyConditions={"pk": comparison("EQ", PK)},
                         ScanIndexForward=not reverse, Limit=5)
            items = []
            for _ in range(len(model) // 5 + 2):
                result = svc.api("ddb", "Query", query)
                self.assertEqual(len(result["Items"]), result["Count"])
                items.extend(result["Items"])
                if not result.get("LastEvaluatedKey"):
                    break
                query["ExclusiveStartKey"] = result["LastEvaluatedKey"]
            else:
                self.fail("query cursor failed to advance")
            self.assertEqual(items, [model[k][1] for k in sorted(model, reverse=reverse)])

        for step in range(256):
            number = rng.randrange(-14, 17)
            verb = rng.choice(("put", "put", "get", "delete", "copy")) if model else "put"
            path = "/records/" + str(number)
            previous, row = model.get(number, (None, None))
            with self.subTest(step=step, verb=verb, number=number):
                if verb == "get":
                    _, body = svc.request("GET", path, status=200 if row else 404)
                    if row:
                        self.assertEqual(body, previous)
                    self.assertEqual(svc.api("ddb", "GetItem", spec(number)).get("Item"), row)
                elif verb == "delete":
                    svc.request("DELETE", path, status=204)
                    result = svc.api("ddb", "DeleteItem", spec(number, ReturnValues="ALL_OLD"))
                    self.assertEqual(result.get("Attributes"), row)
                    model.pop(number, None)
                else:
                    source = None
                    if verb == "copy":
                        source = rng.choice(sorted(model))
                        blob = model[source][0]
                        _, reply = svc.request("PUT", path, headers={"x-amz-copy-source": f"/records/{source}"},
                                               status=400 if source == number else 200)
                    else:
                        blob = rng.randbytes(rng.choice((0, 1, 63, 64, 1023, 4097)))
                        svc.request("PUT", path, blob)
                    if source == number:
                        self.assertEqual(ET.fromstring(reply).findtext("{*}Code"), "InvalidRequest")
                        self.assertEqual(svc.request("GET", path)[1], previous)
                    else:
                        request = put(number, digest={"S": hashlib.sha256(blob).hexdigest()}, revision={"N": str(step)})
                        result = svc.api("ddb", "PutItem", dict(request, ReturnValues="ALL_OLD"))
                        self.assertEqual(result.get("Attributes"), row)
                        model[number] = blob, request["Item"]
                if (step + 1) % 16 == 0:
                    check_catalog(bool(step & 16))
        for number, (blob, row) in sorted(model.items()):
            self.assertEqual(svc.request("GET", "/records/" + str(number))[1], blob)
            self.assertEqual(svc.api("ddb", "GetItem", dict(TableName=TABLE, Key=key(number)))["Item"], row)
