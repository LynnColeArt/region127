"""Features in the Flocigo documentation or library outside cmd/floci."""
from concurrent.futures import ThreadPoolExecutor
import time
from support import Case
from test_ddb import TABLE, definitions, key, put, schema, spec


class QueueAdministration(Case):
    def test_queue_region_precedence(self):
        for env, expected in (({"AWS_DEFAULT_REGION": "eu-west-2"}, "eu-west-2"),
                              ({"AWS_REGION": "us-west-1", "AWS_DEFAULT_REGION": "eu-west-2"}, "us-west-1")):
            with self.subTest(environment=env):
                self.server.stop()
                self.server.env = env
                self.server.start()
                url = self.server.sqs("CreateQueue", QueueName="work").findtext(".//QueueUrl")
                doc = self.server.sqs("GetQueueAttributes", QueueUrl=url, **{"AttributeName.1": "QueueArn"})
                self.assertEqual(doc.findtext(".//Attribute/Value"), f"arn:aws:sqs:{expected}:000000000000:work")

    def test_filter_and_paging(self):
        sqs = self.server.sqs
        for name in ("job-2", "job-1", "other"):
            sqs("CreateQueue", QueueName=name)
        first = sqs("ListQueues", QueueNamePrefix="job-", MaxResults=1)
        self.assertTrue(first.findtext(".//QueueUrl").endswith("/job-1"))
        second = sqs("ListQueues", QueueNamePrefix="job-", MaxResults=1, NextToken=first.findtext(".//NextToken"))
        self.assertTrue(second.findtext(".//QueueUrl").endswith("/job-2"))
        self.assertIsNone(second.findtext(".//NextToken"))
        url = sqs("GetQueueUrl", QueueName="other").findtext(".//QueueUrl")
        sqs("DeleteQueue", QueueUrl=url)
        sqs("GetQueueUrl", QueueName="other", error="AWS.SimpleQueueService.NonExistentQueue")

    def test_configuration_and_counts(self):
        sqs = self.server.sqs
        url = sqs("CreateQueue", QueueName="work").findtext(".//QueueUrl")
        sqs("SetQueueAttributes", QueueUrl=url, **{"Attribute.1.Name": "VisibilityTimeout", "Attribute.1.Value": "8"})
        def attrs():
            doc = sqs("GetQueueAttributes", QueueUrl=url, **{"AttributeName.1": "All"})
            return {a.findtext("Name"): a.findtext("Value") for a in doc.findall(".//Attribute")}
        self.assertEqual(attrs()["QueueArn"], "arn:aws:sqs:us-east-1:000000000000:work")
        self.assertEqual(attrs()["VisibilityTimeout"], "8")
        sqs("GetQueueAttributes", QueueUrl=url, error="InvalidAttributeName", **{"AttributeName.1": "x"})
        sqs("SendMessage", QueueUrl=url, MessageBody="later", DelaySeconds=50)
        sqs("SendMessage", QueueUrl=url, MessageBody="now")
        receipt = sqs("ReceiveMessage", QueueUrl=url).findtext(".//ReceiptHandle")
        self.assertEqual(attrs()["ApproximateNumberOfMessages"], "0")
        self.assertEqual(attrs()["ApproximateNumberOfMessagesDelayed"], "1")
        self.assertEqual(attrs()["ApproximateNumberOfMessagesNotVisible"], "1")
        sqs("ChangeMessageVisibility", QueueUrl=url, ReceiptHandle=receipt, VisibilityTimeout=0)
        self.assertEqual(attrs()["ApproximateNumberOfMessages"], "1")
        sqs("PurgeQueue", QueueUrl=url)
        self.assertEqual(attrs()["ApproximateNumberOfMessagesDelayed"], "0")
        self.assertEqual(attrs()["ApproximateNumberOfMessages"], "0")
        sqs("ChangeMessageVisibility", QueueUrl=url, ReceiptHandle=receipt, VisibilityTimeout=0,
            error="ReceiptHandleIsInvalid")

    def test_removing_queue_wakes_pollers(self):
        sqs = self.server.sqs
        url = sqs("CreateQueue", QueueName="work").findtext(".//QueueUrl")
        with ThreadPoolExecutor(1) as pool:
            future = pool.submit(sqs, "ReceiveMessage", QueueUrl=url, WaitTimeSeconds=4,
                                 error="AWS.SimpleQueueService.NonExistentQueue")
            time.sleep(.05)
            self.assertFalse(future.done())
            sqs("DeleteQueue", QueueUrl=url)
            future.result(timeout=1)


class TableAdministration(Case):
    service = "ddb"

    def create(self, name=TABLE, **extra):
        return self.call("CreateTable", TableName=name, KeySchema=schema("pk", "sk"),
                         AttributeDefinitions=definitions(pk="S", sk="N"), **extra)["TableDescription"]

    def test_batch_keys_projection_and_validation(self):
        self.create()
        self.create("another")
        item = put(2, title={"S": "green"})["Item"]
        self.call("PutItem", **put(1))
        response = self.call("BatchWriteItem", RequestItems={
            TABLE: [{"DeleteRequest": {"Key": key(1)}}, {"PutRequest": {"Item": item}}],
            "another": [{"PutRequest": {"Item": key(1)}}],
        })
        self.assertEqual(response, {"UnprocessedItems": {}})
        got = self.call("BatchGetItem", RequestItems={
            TABLE: dict(Keys=[key(1), key("2.0")], ProjectionExpression="#x", ExpressionAttributeNames={"#x": "title"}),
            "another": dict(Keys=[key(1)]),
        })
        self.assertEqual(got, {"Responses": {TABLE: [{"title": item["title"]}], "another": [key(1)]},
                               "UnprocessedKeys": {}})
        self.fault("BatchGetItem", "ValidationException", RequestItems={TABLE: dict(Keys=[key(1), key("1.00")])})
        self.fault("BatchGetItem", "ValidationException", RequestItems={TABLE: dict(Keys=[key(i) for i in range(101)])})
        self.fault("BatchWriteItem", "ValidationException", RequestItems={TABLE: [
            {"DeleteRequest": {"Key": key(2)}}, {"PutRequest": {"Item": key("2.0")}}]})
        self.fault("BatchWriteItem", "ValidationException", RequestItems={TABLE: [
            {"DeleteRequest": {"Key": key(i)}} for i in range(26)]})
        self.fault("BatchWriteItem", "ResourceNotFoundException", RequestItems={
            TABLE: [{"DeleteRequest": {"Key": key(2)}}], "absent": [{"PutRequest": {"Item": item}}]})
        self.assertEqual(self.call("GetItem", **spec(2))["Item"], item)

    def test_tables_and_tags(self):
        original = [{"Key": "env", "Value": "one"}]
        arn = self.create(Tags=original)["TableArn"]
        self.create("aaa")
        first = self.call("ListTables", Limit=1)
        self.assertEqual(first, {"TableNames": ["aaa"], "LastEvaluatedTableName": "aaa"})
        self.assertEqual(self.call("ListTables", ExclusiveStartTableName="aaa"), {"TableNames": [TABLE]})
        def tags(resource=arn):
            return self.call("ListTagsOfResource", ResourceArn=resource)["Tags"]
        self.assertEqual(tags(), original)
        updated = [{"Key": "env", "Value": "two"}, {"Key": "owner", "Value": ""}]
        self.call("TagResource", ResourceArn=arn, Tags=updated[::-1])
        self.assertEqual(tags(arn.replace("aws:dynamo", "AWS:DYNAMO")), updated)
        self.call("UntagResource", ResourceArn=arn, TagKeys=["owner", "absent"])
        self.server.stop()
        self.server.start()
        self.assertEqual(tags(), updated[:1])
        self.fault("TagResource", "InvalidArn", ResourceArn=arn.replace("dynamodb", "s3"), Tags=original)
        self.fault("TagResource", "ResourceNotFoundException", ResourceArn=arn + "/index/x", Tags=original)
        for invalid in ([], original * 2, [{"Key": "AWS:bad", "Value": "bad"}],
                        [{"Key": str(i), "Value": ""} for i in range(50)]):
            self.fault("TagResource", "ValidationException", ResourceArn=arn, Tags=invalid)
        self.assertEqual(tags(), updated[:1])
        self.call("PutItem", **put(3))
        self.assertEqual(self.call("DescribeTable", TableName=TABLE)["Table"]["ItemCount"], 1)
        self.call("DeleteTable", TableName=TABLE)
        self.fault("ListTagsOfResource", "ResourceNotFoundException", ResourceArn=arn)
        self.create()
        self.assertEqual(self.call("GetItem", **spec(3)), {})
        self.assertEqual(tags(), [])

    def test_index_creation_existing_items_and_rollback(self):
        table = self.create()
        name = dict(IndexName="by-category")
        index = dict(**name, KeySchema=schema("category", "sk"), Projection={"ProjectionType": "KEYS_ONLY"})
        create = dict(TableName=TABLE, AttributeDefinitions=definitions(category="S"),
                      GlobalSecondaryIndexUpdates=[{"Create": index}])
        self.call("PutItem", **put(1, category={"N": "3"}))
        self.fault("UpdateTable", "ValidationException", **create)
        self.assertNotIn("GlobalSecondaryIndexes", self.call("DescribeTable", TableName=TABLE)["Table"])
        self.call("PutItem", **put(1, category={"S": "blue"}, extra={"S": "secret"}))
        self.call("PutItem", **put(3))
        desc = self.call("UpdateTable", **create)["TableDescription"]
        self.assertEqual(desc["ItemCount"], 2)
        arn = desc["GlobalSecondaryIndexes"][0]["IndexArn"]
        self.assertEqual(arn, table["TableArn"] + "/index/by-category")
        tag = [{"Key": "private", "Value": "yes"}]
        self.call("TagResource", ResourceArn=arn, Tags=tag)
        self.assertEqual(self.call("ListTagsOfResource", ResourceArn=table["TableArn"])["Tags"], [])
        self.server.stop()
        self.server.start()
        query = dict(TableName=TABLE, **name, KeyConditionExpression="category = :x",
                     ExpressionAttributeValues={":x": {"S": "blue"}})
        self.assertEqual(self.call("Query", **query)["Items"], [dict(key(1), category={"S": "blue"})])
        self.fault("PutItem", "ValidationException", **put(4, category={"N": "33"}))
        delete = {"Delete": name}
        self.fault("UpdateTable", "ValidationException", TableName=TABLE, GlobalSecondaryIndexUpdates=[
            delete, {"Delete": {"IndexName": "missing"}}])
        self.assertEqual(self.call("ListTagsOfResource", ResourceArn=arn)["Tags"], tag)
        capacity = {"ReadCapacityUnits": 7, "WriteCapacityUnits": 2}
        changed = self.call("UpdateTable", TableName=TABLE, GlobalSecondaryIndexUpdates=[
            {"Update": dict(**name, ProvisionedThroughput=capacity)}])["TableDescription"]
        self.assertEqual(changed["GlobalSecondaryIndexes"][0]["ProvisionedThroughput"]["ReadCapacityUnits"], 7)
        self.call("UpdateTable", TableName=TABLE, GlobalSecondaryIndexUpdates=[delete])
        self.fault("Query", "ValidationException", **query)
        self.call("UpdateTable", **create)
        self.assertEqual(self.call("ListTagsOfResource", ResourceArn=arn)["Tags"], [])

    def test_table_capacity_streams_and_protection(self):
        self.create(BillingMode="PAY_PER_REQUEST")
        change = dict(TableName=TABLE, BillingMode="PROVISIONED", DeletionProtectionEnabled=True,
                      ProvisionedThroughput=dict(ReadCapacityUnits=7, WriteCapacityUnits=3),
                      StreamSpecification=dict(StreamEnabled=True, StreamViewType="NEW_IMAGE"))
        desc = self.call("UpdateTable", **change)["TableDescription"]
        self.assertTrue(desc["LatestStreamArn"].startswith(desc["TableArn"] + "/stream/"))
        self.assertEqual(desc["ProvisionedThroughput"]["WriteCapacityUnits"], 3)
        self.fault("DeleteTable", "ValidationException", TableName=TABLE)
        self.fault("UpdateTable", "ValidationException", TableName=TABLE, KeySchema=schema("new", "sk"))
        desc = self.call("UpdateTable", TableName=TABLE, DeletionProtectionEnabled=False,
                         StreamSpecification=dict(StreamEnabled=False))["TableDescription"]
        self.assertNotIn("LatestStreamArn", desc)
        self.call("DeleteTable", TableName=TABLE)


class Statements(Case):
    service = "ddb"

    def setUp(self):
        super().setUp()
        self.call("CreateTable", TableName=TABLE, KeySchema=schema("pk", "sk"),
                  AttributeDefinitions=definitions(pk="S", sk="N"))

    def execute(self, statement, *parameters, **kwargs):
        return self.call("ExecuteStatement", Statement=statement, Parameters=list(parameters), **kwargs)

    def test_roundtrip(self):
        insert = """INSERT INTO "records" VALUE {'pk': ?, 'sk': 1, 'title': 'it''s', 'count': 0,
                    'active': True, 'details': {'items': [-2, null]}}"""
        pk = {"S": "a' OR 1=1 ; ? WHERE"}
        self.execute(insert, pk)
        self.fault("ExecuteStatement", "DuplicateItemException", Statement=insert, Parameters=[pk])
        rows = self.execute('select title, "count", details.items[0] from records WHERE pk=? AND active=true;', pk)
        self.assertEqual(rows["Items"], [dict(title={"S": "it's"}, count={"N": "0"},
                                              details={"M": {"items": {"L": [{"N": "-2"}]}}})])
        updated = self.execute('UPDATE "records" SET "count" = "count" + ?, title = ? '
                               'WHERE pk = ? AND sk=1 RETURNING MODIFIED NEW *',
                               {"N": "0.1"}, {"S": "all done"}, pk)
        self.assertEqual(updated["Items"], [dict(count={"N": "0.1"}, title={"S": "all done"})])
        delete = 'DELETE FROM records WHERE sk = 1 AND pk = ? AND "count" = ? RETURNING ALL OLD *'
        self.fault("ExecuteStatement", "ConditionalCheckFailedException", Statement=delete, Parameters=[pk, {"N": "1"}])
        self.assertEqual(self.execute(delete, pk, {"N": "0.1"})["Items"][0]["title"], {"S": "all done"})
        self.assertEqual(self.execute("select * from records")["Items"], [])

    def test_paging_and_bounds(self):
        for i in (2, 3, 11):
            self.execute("INSERT INTO records VALUE ?", {"M": key(i)})
        query = "SELECT sk FROM records WHERE pk='p' ORDER BY sk DESC"
        page = self.execute(query, Limit=1)
        self.assertEqual(page["Items"], [{"sk": {"N": "11"}}])
        rest = self.execute(query, NextToken=page["NextToken"])
        self.assertEqual(rest["Items"], [{"sk": {"N": "3"}}, {"sk": {"N": "2"}}])
        self.assertNotIn("NextToken", rest)
        self.fault("ExecuteStatement", "ValidationException", Statement="select * from records", NextToken=page["NextToken"])
        for sql in ("UPDATE records SET x='oops'", "DELETE FROM records WHERE pk='p'",
                    "DELETE FROM records WHERE sk=2 AND pk='p' OR sk=3", "SELECT * FROM records; DELETE FROM records",
                    "SELECT count FROM records", "SELECT * FROM records WHERE pk=?", "SELECT * FROM records ORDER BY sk",
                    "SELECT * FROM records WHERE pk='oops", "INSERT INTO records VALUE {'x':" + "[" * 90 + "1" + "]" * 90 + "}"):
            with self.subTest(sql=sql):
                self.fault("ExecuteStatement", "ValidationException", Statement=sql)
        self.assertEqual(len(self.execute("select * from records")["Items"]), 3)
