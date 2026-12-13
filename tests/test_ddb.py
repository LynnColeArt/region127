"""DynamoDB behavior shared with the mounted Flocigo HTTP service."""
from support import Case

TABLE = "records"
PK = {"S": "p"}


def schema(pk, sk):
    return [dict(AttributeName=pk, KeyType="HASH"), dict(AttributeName=sk, KeyType="RANGE")]


def definitions(**fields):
    return [dict(AttributeName=name, AttributeType=typ) for name, typ in fields.items()]


def key(number):
    return dict(pk=PK, sk={"N": str(number)})


def spec(number, **extras):
    return dict(TableName=TABLE, Key=key(number), **extras)


def put(number, **fields):
    return dict(TableName=TABLE, Item=dict(key(number), **fields))


def comparison(op, *values):
    return dict(ComparisonOperator=op, AttributeValueList=list(values))


class DynamoDB(Case):
    service = "ddb"

    def create(self, indexes=False):
        attrs = dict(pk="S", sk="N")
        opts = {}
        if indexes:
            attrs.update(category="S", timestamp="N")
            opts.update(GlobalSecondaryIndexes=[dict(IndexName="categories", KeySchema=schema("category", "sk"),
                                                      Projection=dict(ProjectionType="ALL"))],
                        LocalSecondaryIndexes=[dict(IndexName="bytime", KeySchema=schema("pk", "timestamp"),
                                                     Projection=dict(ProjectionType="KEYS_ONLY"))])
        return self.call("CreateTable", TableName=TABLE, KeySchema=schema("pk", "sk"),
                         AttributeDefinitions=definitions(**attrs), StreamSpecification=dict(StreamEnabled=True),
                         BillingMode="PAY_PER_REQUEST", **opts)["TableDescription"]

    def test_key_validation(self):
        self.create()
        self.call("PutItem", **put(1, status={"S": "original"}))
        for op in ("GetItem", "PutItem", "DeleteItem", "UpdateItem"):
            field = "Item" if op == "PutItem" else "Key"
            for item in (None, {}, {"pk": {"S": ""}, "sk": {"N": "1"}},
                         {"pk": {"N": "1"}, "sk": {"N": "1"}}, {"pk": PK, "sk": {"N": "bad"}}):
                with self.subTest(op=op, item=item):
                    data = {field: item} if item is not None else {}
                    self.fault(op, "ValidationException", TableName=TABLE, **data)
        self.assertEqual(self.call("GetItem", **spec(1))["Item"]["status"], {"S": "original"})

    def test_schema_and_validation(self):
        desc = self.create(indexes=True)
        self.assertEqual(desc["TableArn"], "arn:aws:dynamodb:us-east-1:000000000000:table/records")
        self.assertEqual(desc["TableStatus"], "ACTIVE")
        self.assertEqual(desc["BillingModeSummary"]["BillingMode"], "PAY_PER_REQUEST")
        self.assertEqual(desc["StreamSpecification"]["StreamViewType"], "NEW_AND_OLD_IMAGES")
        self.assertEqual(desc["LatestStreamArn"], desc["TableArn"] + "/stream/" + desc["LatestStreamLabel"])
        self.assertEqual(desc["GlobalSecondaryIndexes"][0]["IndexStatus"], "ACTIVE")
        self.assertEqual(desc["LocalSecondaryIndexes"][0]["IndexName"], "bytime")
        self.fault("CreateTable", "ResourceInUseException", TableName=TABLE, KeySchema=schema("pk", "sk"),
                   AttributeDefinitions=definitions(pk="S", sk="N"))
        self.fault("CreateTable", "ValidationException", TableName="invalid", KeySchema=schema("pk", "sk"),
                   AttributeDefinitions=definitions(pk="S"))
        self.fault("PutItem", "ValidationException", **put(1, category={"N": "1"}))
        self.fault("PutItem", "ValidationException", **put(1, bad={"SS": []}))
        self.fault("GetItem", "ValidationException", TableName=TABLE, Key={"pk": PK})
        self.fault("GetItem", "ResourceNotFoundException", TableName="missing", Key=key(1))
        self.fault("GetItem", "ValidationException", **spec(1, ReturnConsumedCapacity="INVALID"))

    def test_conditions_projection_and_return_values(self):
        self.create()
        old = put(1, title={"S": "red"}, tags={"SS": ["red", "blue"]})
        self.call("PutItem", **old, ConditionExpression="attribute_not_exists(pk)")
        self.fault("PutItem", "ConditionalCheckFailedException", **put(1), ConditionExpression="attribute_not_exists(pk)")
        self.fault("DeleteItem", "ConditionalCheckFailedException", **spec(1), Expected={"title": {"Exists": False}})
        self.assertEqual(self.call("GetItem", **spec("1.00"))["Item"], old["Item"])
        for projection in ({"ProjectionExpression": "pk,title"}, {"AttributesToGet": ["pk", "title"]}):
            self.assertEqual(self.call("GetItem", **spec(1), **projection)["Item"], dict(pk=PK, title={"S": "red"}))
        new = put(1, title={"S": "green"})
        result = self.call("PutItem", **new, Expected={"title": dict(Value={"S": "red"})}, ReturnValues="ALL_OLD")
        self.assertEqual(result["Attributes"], old["Item"])
        self.assertEqual(self.call("DeleteItem", **spec(1, ReturnValues="ALL_OLD"),
                                   ConditionExpression="attribute_exists(pk)")["Attributes"], new["Item"])
        self.assertEqual(self.call("GetItem", **spec(1)), {})

    def test_query_operators_and_validation_messages(self):
        self.create()
        for i in (3, 2, 1):
            self.call("PutItem", **put(i))
        query = dict(TableName=TABLE, KeyConditions={"pk": comparison("eq", PK)})
        for op, values, expected in [
            ("EQ", [2], [2]), ("LT", [2], [1]), ("LE", [2], [1, 2]),
            ("GT", [2], [3]), ("GE", [2], [2, 3]), ("between", [1, 2], [1, 2]),
        ]:
            query["KeyConditions"]["sk"] = comparison(op, *[{"N": str(i)} for i in values])
            rows = self.call("Query", **query)["Items"]
            self.assertEqual(rows, [key(i) for i in expected])
        for invalid in [comparison("OTHER", PK), comparison("BETWEEN", {"N": "2"}), comparison("EQ"),
                        comparison("NE", {"N": "1"}), comparison("BEGINS_WITH", {"N": "2"}),
                        comparison("EQ", {"S": "wrong"})]:
            query["KeyConditions"]["sk"] = invalid
            self.fault("Query", "ValidationException", **query)
        del query["KeyConditions"]["sk"]
        for options in [{"Select": "ALL_PROJECTED_ATTRIBUTES"}, {"Select": "SPECIFIC_ATTRIBUTES"},
                        {"Select": "wrong"}, {"Select": "COUNT", "ProjectionExpression": "pk"},
                        {"QueryFilter": {"sk": comparison("EQ", {"N": "1"})}}]:
            self.fault("Query", "ValidationException", **query, **options)
        self.fault("GetItem", "ValidationException", **spec(1, ProjectionExpression="pk,pk"))
        self.fault("UpdateItem", "ValidationException", **spec(1, UpdateExpression="SET title = pk",
                                                              ReturnValues="wrong"))
        self.assertEqual(self.call("GetItem", **spec(1))["Item"], key(1))

    def test_query_numeric_order_and_filtered_page(self):
        self.create()
        for n in [10, 1, -2, 2]:
            self.call("PutItem", **put(n, active={"BOOL": n > 1}))
        query = dict(TableName=TABLE, KeyConditions=dict(pk=comparison("EQ", PK)),
                     QueryFilter=dict(active=comparison("EQ", {"BOOL": True})))
        page = self.call("Query", **query, Limit=2)
        self.assertEqual((page["Count"], page["ScannedCount"]), (0, 2))
        self.assertEqual(page["LastEvaluatedKey"], key(1))
        nxt = self.call("Query", **query, Limit=2, ExclusiveStartKey=page["LastEvaluatedKey"], AttributesToGet=["sk"])
        self.assertEqual(nxt["Items"], [{"sk": {"N": "2"}}, {"sk": {"N": "10"}}])
        self.assertNotIn("LastEvaluatedKey", nxt)
        reverse = self.call("Query", **query, ScanIndexForward=False, Limit=1)
        self.assertEqual(reverse["Items"][0]["sk"], {"N": "10"})
        self.assertEqual(self.call("Query", **query, Select="COUNT"), {"Count": 2, "ScannedCount": 4})
        self.fault("Query", "ValidationException", **query, Limit=0)
        self.fault("Query", "ValidationException", **query, FilterExpression="attribute_exists(pk)")
        self.fault("Query", "ValidationException", TableName=TABLE, KeyConditions=dict(sk=comparison("EQ", PK)))

    def test_query_secondary_and_restart(self):
        self.create(indexes=True)
        category = {"S": "z"}
        for n in (2, 1):
            self.call("PutItem", **put(n, category=category, timestamp={"N": str(-n)}))
        self.call("PutItem", **put(3))
        global_query = dict(TableName=TABLE, IndexName="categories", KeyConditions=dict(category=comparison("EQ", category)))
        local_query = dict(TableName=TABLE, IndexName="bytime", KeyConditions=dict(pk=comparison("EQ", PK)))
        for attempt in range(2):
            if attempt:
                self.server.stop()
                self.server.start()
            self.assertEqual([i["sk"]["N"] for i in self.call("Query", **global_query)["Items"]], ["1", "2"])
            self.assertEqual([i["timestamp"]["N"] for i in self.call("Query", **local_query)["Items"]], ["-2", "-1"])
        self.fault("Query", "ValidationException", **global_query, ConsistentRead=True)
        self.fault("Query", "ValidationException", **dict(global_query, IndexName="missing"))

    def test_update_upsert_and_conditions(self):
        self.create()
        result = self.call("UpdateItem", **spec(4), ConditionExpression="attribute_not_exists(pk)", ReturnValues="ALL_NEW")
        self.assertEqual(result["Attributes"], key(4))
        self.fault("UpdateItem", "ConditionalCheckFailedException", **spec(4),
                   ConditionExpression="attribute_not_exists(pk)")
        self.assertEqual(self.call("GetItem", **spec(4))["Item"], key(4))

    def test_transaction_cancellation_and_reads(self):
        self.create()
        tx = [dict(Put=put(1, title={"S": "one"})), dict(Put=put(2, title={"S": "two"}))]
        self.call("TransactWriteItems", TransactItems=tx)
        read = [dict(Get=spec(n, ProjectionExpression="title")) for n in (2, 3, 1)]
        # /ddb/ preserves Go's additional Item wrapper. /ddb accepts SDK clients.
        responses = self.call("TransactGetItems", TransactItems=read)["Responses"]
        self.assertEqual(responses, [{"Item": {"Item": {"title": {"S": "two"}}}}, {},
                                     {"Item": {"Item": {"title": {"S": "one"}}}}])
        cancel = [dict(Delete=spec(1)), dict(ConditionCheck=spec(2, ConditionExpression="attribute_not_exists(pk)",
                                                              ReturnValuesOnConditionCheckFailure="ALL_OLD"))]
        result = self.fault("TransactWriteItems", "TransactionCanceledException", TransactItems=cancel)
        self.assertEqual([x["Code"] for x in result["CancellationReasons"]], ["None", "ConditionalCheckFailed"])
        self.assertEqual(result["CancellationReasons"][1]["Item"], tx[1]["Put"]["Item"])
        self.assertEqual(self.call("GetItem", **spec(1))["Item"], tx[0]["Put"]["Item"])
        self.fault("TransactWriteItems", "ValidationException", TransactItems=[cancel[0], cancel[0]])
        self.fault("TransactWriteItems", "ValidationException", TransactItems=[])
        self.fault("TransactGetItems", "ValidationException", TransactItems=[])
        self.fault("TransactGetItems", "ValidationException", TransactItems=read + read)
