"""Optional round trips through unmodified boto3 clients using loopback only."""
import json
import unittest
import boto3
from botocore.config import Config
from support import Case, Server
from urllib.parse import urlsplit
from test_lambda import package


class SDK(Case):
    def setUp(self):
        # Exercise an independent signer for the eight Flocigo services, Logs and Metrics. The mixed
        # protocol test also uses intentionally unsigned Query requests.
        flags = [] if self._testMethodName == "test_sqs_protocol_interop" else ["-verify-signatures"]
        env = dict(REGION127_ACCESS_KEY_ID="fixture", REGION127_SECRET_ACCESS_KEY="fixture")
        self.server = self.enterContext(Server(persistent=True, flags=flags, env=env))

    def client(self, service, signature=None):
        route = {"s3": "", "dynamodb": "/ddb", "events": "/eventbridge", "lambda": "",
                 "stepfunctions": "/sfn", "sqs": "/sqs", "s3vectors": "/s3vectors",
                 "kinesis": "/kinesis", "logs": "/logs", "cloudwatch": "/cloudwatch"}[service]
        return boto3.client(service, endpoint_url="http://" + self.server.host + route,
                            config=Config(signature_version=signature, retries={"max_attempts": 0}, proxies={}, s3={"addressing_style": "path"}),
                            region_name="us-east-1", aws_access_key_id="fixture", aws_secret_access_key="fixture")

    def test_s3(self):
        s3 = self.client("s3")
        s3.create_bucket(Bucket="samples")
        self.assertEqual([b["Name"] for b in s3.list_buckets()["Buckets"]], ["samples"])
        key = dict(Bucket="samples", Key="a b/雪.txt")
        s3.put_object(**key, Body=b"abc", Metadata={"typed": "yes"})
        head = s3.head_object(**key)
        self.assertEqual(head["Metadata"]["typed"], "yes")
        self.assertEqual(s3.list_objects_v2(Bucket="samples")["Contents"][0]["Key"], key["Key"])
        self.assertEqual(s3.get_object(**key, Range="bytes=1-")["Body"].read(), b"bc")
        s3.delete_objects(Bucket="samples", Delete={"Objects": [{"Key": key["Key"]}]})
        s3.delete_bucket(Bucket="samples")

    def test_fixture_prefixes(self):
        new = self.server.env
        old = dict(FLOCIZIG_ACCESS_KEY_ID="fixture", FLOCIZIG_SECRET_ACCESS_KEY="fixture")
        for env in (old, dict(new, FLOCIZIG_ACCESS_KEY_ID="unused", FLOCIZIG_SECRET_ACCESS_KEY="unused")):
            with self.subTest(keys=sorted(env)):
                self.server.stop()
                self.server.env = env
                self.server.start()
                self.request("GET", "/", status=403)
                self.assertEqual(self.client("s3").list_buckets()["Buckets"], [])

    def test_presigned(self):
        self.request("GET", "/", status=403)
        self.client("s3").create_bucket(Bucket="sample")
        for version in ("s3v4", "s3"):
            with self.subTest(version=version):
                client = self.client("s3", signature=version)
                obj = dict(Bucket="sample", Key="key/" + version + " + snow 雪.txt")
                def path(operation):
                    url = client.generate_presigned_url(operation, Params=obj, ExpiresIn=300)
                    u = urlsplit(url)
                    self.assertEqual(u.netloc, self.server.host)
                    return u.path + "?" + u.query
                put = path("put_object")
                self.request("PUT", put, body=b"payload")
                get = path("get_object")
                self.assertEqual(self.request("GET", get)[1], b"payload")
                self.request("GET", get.replace("key/", "other/"), status=403)
                self.request("GET", get, headers={"Host": "unused"}, status=403 if version == "s3v4" else 200)
                self.assertEqual(client.get_object(**obj)["Body"].read(), b"payload")
                self.request("GET", put, status=403)

    def test_dynamodb(self):
        db = self.client("dynamodb")
        table = {"TableName": "inventory"}
        db.create_table(**table, KeySchema=[dict(AttributeName="pk", KeyType="HASH")],
                        AttributeDefinitions=[dict(AttributeName="pk", AttributeType="S")], BillingMode="PAY_PER_REQUEST")
        key = {"pk": {"S": "item"}}
        db.put_item(**table, Item=key, ConditionExpression="attribute_not_exists(pk)")
        change = db.update_item(**table, Key=key, UpdateExpression="SET amount = :v",
                                ExpressionAttributeValues={":v": {"N": "4.1"}}, ReturnValues="ALL_NEW")
        self.assertEqual(change["Attributes"]["amount"], {"N": "4.1"})
        self.assertEqual(db.get_item(**table, Key=key)["Item"], change["Attributes"])
        reads = db.transact_get_items(TransactItems=[{"Get": dict(**table, Key=key)}])
        self.assertEqual(reads["Responses"], [{"Item": change["Attributes"]}])
        self.assertEqual(db.query(**table, KeyConditionExpression="pk = :x",
                                  ExpressionAttributeValues={":x": key["pk"]})["Count"], 1)
        with self.assertRaises(db.exceptions.ConditionalCheckFailedException):
            db.put_item(**table, Item=key, ConditionExpression="attribute_not_exists(pk)")

    def test_dynamo_admin(self):
        db = self.client("dynamodb")
        table = {"TableName": "inventory"}
        desc = db.create_table(**table, KeySchema=[dict(AttributeName="pk", KeyType="HASH")],
                               AttributeDefinitions=[dict(AttributeName="pk", AttributeType="S")],
                               BillingMode="PAY_PER_REQUEST", Tags=[{"Key": "stage", "Value": "local"}])
        arn = desc["TableDescription"]["TableArn"]
        self.assertEqual(db.list_tags_of_resource(ResourceArn=arn)["Tags"][0]["Value"], "local")
        db.untag_resource(ResourceArn=arn, TagKeys=["stage"])
        db.tag_resource(ResourceArn=arn, Tags=[dict(Key="foo", Value="bar")])
        self.assertEqual(db.list_tags_of_resource(ResourceArn=arn)["Tags"], [dict(Key="foo", Value="bar")])
        keys = [{"pk": {"S": str(n)}} for n in range(3)]
        batch = [{"PutRequest": {"Item": key}} for key in keys]
        self.assertEqual(db.batch_write_item(RequestItems={"inventory": batch})["UnprocessedItems"], {})
        got = db.batch_get_item(RequestItems={"inventory": {"Keys": keys}})
        self.assertEqual(got["Responses"]["inventory"], keys)
        self.assertEqual(db.scan(**table, Select="COUNT")["Count"], 3)
        db.update_table(**table, StreamSpecification={"StreamEnabled": True, "StreamViewType": "KEYS_ONLY"})
        self.assertTrue(db.describe_table(**table)["Table"]["StreamSpecification"]["StreamEnabled"])
        self.assertEqual(db.list_tables()["TableNames"], ["inventory"])
        db.delete_table(**table)

    def test_statements(self):
        db = self.client("dynamodb")
        db.create_table(TableName="inventory", KeySchema=[dict(AttributeName="pk", KeyType="HASH")],
                        AttributeDefinitions=[dict(AttributeName="pk", AttributeType="S")], BillingMode="PAY_PER_REQUEST")
        request = dict(Statement='INSERT INTO "inventory" VALUE {\'pk\': ?, \'qty\': 2}', Parameters=[{"S": "sku"}])
        db.execute_statement(**request)
        with self.assertRaises(db.exceptions.DuplicateItemException):
            db.execute_statement(**request)
        result = db.execute_statement(Statement='UPDATE inventory SET qty=qty+1 WHERE pk=? RETURNING ALL NEW *',
                                      Parameters=[{"S": "sku"}])
        self.assertEqual(result["Items"][0]["qty"], {"N": "3"})
        self.assertEqual(db.execute_statement(Statement="SELECT qty FROM inventory")["Items"], [{"qty": {"N": "3"}}])
        db.execute_statement(Statement="DELETE FROM inventory WHERE pk='sku'")
        self.assertEqual(db.execute_statement(Statement="SELECT * FROM inventory")["Items"], [])

    def test_sqs(self):
        sqs = self.client("sqs")
        url = sqs.create_queue(QueueName="jobs")["QueueUrl"]
        fields = {"QueueUrl": url}
        payload = {"data": {"BinaryValue": b"\0\xff", "DataType": "Binary"}}
        sent = sqs.send_message(**fields, MessageBody="do work", MessageAttributes=payload)
        got = sqs.receive_message(**fields, MessageAttributeNames=["All"])["Messages"][0]
        self.assertEqual(got["MessageId"], sent["MessageId"])
        self.assertEqual(got["Body"], "do work")
        self.assertEqual(got["MessageAttributes"], payload)
        sqs.delete_message(**fields, ReceiptHandle=got["ReceiptHandle"])
        self.assertFalse(sqs.receive_message(**fields).get("Messages"))

    def test_logs(self):
        logs = self.client("logs")
        logs.create_log_group(logGroupName="app", tags={"env": "test"})
        logs.create_log_stream(logGroupName="app", logStreamName="main")
        token = logs.put_log_events(logGroupName="app", logStreamName="main", logEvents=[
            {"timestamp": 1000, "message": "hello"},
            {"timestamp": 2000, "message": "error"},
        ])["nextSequenceToken"]
        self.assertTrue(token)
        groups = logs.describe_log_groups(logGroupNamePrefix="app")["logGroups"]
        self.assertEqual(groups[0]["logGroupName"], "app")
        self.assertEqual(groups[0]["storedBytes"], 62)
        stream = logs.describe_log_streams(logGroupName="app")["logStreams"][0]
        self.assertEqual(stream["logStreamName"], "main")
        page = logs.get_log_events(logGroupName="app", logStreamName="main", startFromHead=True)
        self.assertEqual([e["message"] for e in page["events"]], ["hello", "error"])
        self.assertEqual([e["message"] for e in logs.filter_log_events(
            logGroupName="app", filterPattern="hello")["events"]], ["hello"])
        self.assertEqual(logs.list_tags_log_group(logGroupName="app")["tags"], {"env": "test"})
        logs.delete_log_group(logGroupName="app")
        self.assertEqual(logs.describe_log_groups()["logGroups"], [])

    def test_metrics(self):
        metrics = self.client("cloudwatch")
        metrics.put_metric_data(Namespace="App", MetricData=[
            {"MetricName": "Latency", "Value": 2, "Unit": "Count",
             "Dimensions": [{"Name": "Env", "Value": "test"}]},
        ])
        listed = metrics.list_metrics(Namespace="App")["Metrics"]
        self.assertEqual(listed[0]["MetricName"], "Latency")
        stats = metrics.get_metric_statistics(
            Namespace="App", MetricName="Latency", Period=60,
            StartTime="2020-01-01T00:00:00Z", EndTime="2030-01-01T00:00:00Z",
            Statistics=["Average", "Sum"], Dimensions=[{"Name": "Env", "Value": "test"}])
        self.assertEqual(stats["Datapoints"][0]["Average"], 2)
        metrics.put_metric_alarm(AlarmName="high", MetricName="Latency", Namespace="App",
                                 Statistic="Average", Period=60, EvaluationPeriods=1,
                                 Threshold=3, ComparisonOperator="GreaterThanThreshold",
                                 Tags=[{"Key": "team", "Value": "core"}])
        alarm = metrics.describe_alarms(AlarmNames=["high"])["MetricAlarms"][0]
        self.assertEqual(alarm["StateValue"], "INSUFFICIENT_DATA")
        metrics.set_alarm_state(AlarmName="high", StateValue="ALARM", StateReason="test")
        self.assertEqual(metrics.describe_alarms(AlarmNames=["high"])["MetricAlarms"][0]["StateValue"], "ALARM")
        self.assertEqual(metrics.list_tags_for_resource(ResourceARN=alarm["AlarmArn"])["Tags"],
                         [{"Key": "team", "Value": "core"}])
        metrics.tag_resource(ResourceARN=alarm["AlarmArn"], Tags=[{"Key": "owner", "Value": "me"}])
        metrics.untag_resource(ResourceARN=alarm["AlarmArn"], TagKeys=["team"])
        self.assertEqual(metrics.list_tags_for_resource(ResourceARN=alarm["AlarmArn"])["Tags"],
                         [{"Key": "owner", "Value": "me"}])
        metrics.delete_alarms(AlarmNames=["high"])

    def test_sqs_protocol_interop(self):
        client = self.client("sqs")
        url = client.create_queue(QueueName="inbox")["QueueUrl"]
        client.send_message(QueueUrl=url, MessageBody="inspect")
        msg = self.server.sqs("ReceiveMessage", QueueUrl=url).find(".//Message")
        self.assertEqual(msg.findtext("Body"), "inspect")
        stats = client.get_queue_attributes(QueueUrl=url, AttributeNames=["All"])["Attributes"]
        self.assertEqual(stats["ApproximateNumberOfMessagesNotVisible"], "1")
        client.change_message_visibility(QueueUrl=url, ReceiptHandle=msg.findtext("ReceiptHandle"), VisibilityTimeout=0)
        visible = self.server.sqs("GetQueueAttributes", QueueUrl=url, **{"AttributeName.1": "ApproximateNumberOfMessages"})
        self.assertEqual(visible.findtext(".//Value"), "1")
        client.purge_queue(QueueUrl=url)
        client.delete_queue(QueueUrl=url)

    def test_lambda(self):
        client = self.client("lambda")
        fn = dict(FunctionName="echo")
        raw = package()
        client.create_function(**fn, Runtime="python3.12", Role="arn:aws:iam::000000000000:role/test",
                               Handler="main.handler", Code={"ZipFile": raw})
        self.assertEqual(client.get_function(**fn)["Configuration"]["CodeSize"], len(raw))
        invocation = client.invoke(**fn, Payload=b'{"request":"test"}', LogType="Tail")
        self.assertEqual(invocation["Payload"].read(), b'{"request":"test"}')
        self.assertEqual(invocation["ExecutedVersion"], "$LATEST")
        client.delete_function(**fn)

    def test_events(self):
        events = self.client("events")
        events.create_event_bus(Name="bus")
        pat = json.dumps({"source": ["sample"]})
        req = dict(EventBusName="bus", Name="rule")
        events.put_rule(**req, EventPattern=pat)
        self.assertEqual(json.loads(events.describe_rule(**req)["EventPattern"]), {"source": ["sample"]})
        result = events.put_events(Entries=[dict(EventBusName="bus", Source="sample",
                                                  DetailType="test", Detail='{"ok":true}')])
        self.assertEqual(result["FailedEntryCount"], 0)
        self.assertTrue(result["Entries"][0]["EventId"])

    def test_event_pattern_result(self):
        client = self.client("events")
        pattern = json.dumps({"source": ["sample"], "detail": {"n": [{"numeric": [">", 5]}]}})
        for n in (5, 6):
            event = json.dumps({"source": "sample", "detail": {"n": n}})
            self.assertEqual(client.test_event_pattern(EventPattern=pattern, Event=event)["Result"], n == 6)

    def test_stepfunctions(self):
        states = self.client("stepfunctions")
        definition = {"StartAt": "done", "States": {"done": {"Type": "Succeed"}}}
        arn = states.create_state_machine(name="simple", definition=json.dumps(definition),
                                          roleArn="arn:aws:iam::000000000000:role/test")["stateMachineArn"]
        desc = states.describe_state_machine(stateMachineArn=arn)
        self.assertEqual(desc["roleArn"], "arn:aws:iam::000000000000:role/test")
        self.assertEqual(desc["type"], "STANDARD")
        self.assertEqual(json.loads(desc["definition"]), definition)
        self.assertEqual(states.list_state_machines()["stateMachines"][0]["type"], "STANDARD")
        execution = states.start_execution(stateMachineArn=arn, input='{"n":1}')["executionArn"]
        summary = states.describe_execution(executionArn=execution)
        self.assertEqual(summary["status"], "SUCCEEDED")
        self.assertIn("stopDate", summary)
        self.assertTrue(execution.startswith("arn:aws:states:us-east-1:000000000000:execution:simple:"))
        self.assertEqual(json.loads(summary["output"]), {"n": 1})

    def test_execution_ids_and_failures(self):
        states = self.client("stepfunctions")
        executions = {}
        for name in ("first", "second"):
            definition = {"StartAt": "bad", "States": {"bad": {"Type": "Fail", "Error": "Failed", "Cause": name}}}
            arn = states.create_state_machine(name=name, definition=json.dumps(definition),
                                              roleArn="arn:aws:iam::000000000000:role/test")["stateMachineArn"]
            executions[name] = states.start_execution(stateMachineArn=arn, name="same", input="{}")["executionArn"]
            failed = states.list_executions(stateMachineArn=arn, statusFilter="FAILED")["executions"]
            self.assertEqual(len(failed), 1)
            self.assertIn("stopDate", failed[0])
            self.assertFalse(states.list_executions(stateMachineArn=arn, statusFilter="RUNNING")["executions"])
        for name, execution in executions.items():
            summary = states.describe_execution(executionArn=execution)
            self.assertEqual(summary["error"], "Failed")
            self.assertEqual(summary["cause"], name)
            self.assertNotIn("output", summary)

    def test_shards(self):
        client = self.client("kinesis")
        stream = dict(StreamName="stream")
        client.create_stream(**stream, ShardCount=3)
        info = client.describe_stream(**stream)["StreamDescription"]
        summary = client.describe_stream_summary(**stream)["StreamDescriptionSummary"]
        self.assertEqual(summary["OpenShardCount"], 3)
        self.assertEqual(summary["StreamCreationTimestamp"], info["StreamCreationTimestamp"])
        shards = client.list_shards(**stream)["Shards"]
        self.assertEqual(shards, info["Shards"])
        start = 0
        for shard in shards:
            span = shard["HashKeyRange"]
            self.assertEqual(span["StartingHashKey"], str(start))
            start = int(span["EndingHashKey"]) + 1
        self.assertEqual(start, 2**128)
        batch = client.put_records(**stream, Records=[dict(Data=b"hello", PartitionKey="key")])
        self.assertEqual(batch["FailedRecordCount"], 0)
        self.assertNotIn("ErrorCode", batch["Records"][0])

    def test_kinesis(self):
        client = self.client("kinesis")
        stream = dict(StreamName="records")
        client.create_stream(**stream, ShardCount=1)
        record = client.put_record(**stream, Data=b"test", PartitionKey="key")
        cursor = client.get_shard_iterator(**stream, ShardId=record["ShardId"],
                                            ShardIteratorType="TRIM_HORIZON")["ShardIterator"]
        records = client.get_records(ShardIterator=cursor)
        self.assertTrue(records["NextShardIterator"])
        got = records["Records"][0]
        self.assertEqual(got["PartitionKey"], "key")
        self.assertEqual(got["Data"], b"test")

    def test_s3vectors(self):
        vec = self.client("s3vectors")
        index = dict(vectorBucketName="samples", indexName="test")
        vec.create_vector_bucket(vectorBucketName="samples")
        vec.create_index(**index, dataType="float32", dimension=2, distanceMetric="cosine")
        data = {"float32": [1., 0.]}
        vec.put_vectors(**index, vectors=[{"key": "abc", "data": data}])
        self.assertEqual(vec.get_vectors(**index, keys=["abc"], returnData=True)["vectors"][0]["data"], data)
        result = vec.query_vectors(**index, topK=1, queryVector=data, returnDistance=True)
        self.assertEqual(result["vectors"][0]["key"], "abc")
        self.assertAlmostEqual(result["vectors"][0]["distance"], 0)


if __name__ == "__main__":
    unittest.main()
