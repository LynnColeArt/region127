import os
import time
from support import Case


class Logs(Case):
    service = "logs"

    def setUp(self):
        if os.environ.get("REGION127_PARITY"):
            self.skipTest("CloudWatch Logs has no Flocigo counterpart")
        super().setUp()

    def create(self, name="app", **extra):
        self.call("CreateLogGroup", logGroupName=name, **extra)
        self.call("CreateLogStream", logGroupName=name, logStreamName="main")

    def call(self, op, path="/logs", **payload):
        return self.server.api(self.service, op, payload, path=path)

    def fault(self, op, code, status=400, path="/logs", **payload):
        return self.server.api(self.service, op, payload, status=status, error=code, path=path)

    def put(self, *messages, group="app", stream="main"):
        events = [{"timestamp": 1000 + i, "message": message} for i, message in enumerate(messages)]
        return self.call("PutLogEvents", logGroupName=group, logStreamName=stream, logEvents=events)

    def test_groups_and_streams(self):
        self.create()
        self.fault("CreateLogGroup", "ResourceAlreadyExistsException", logGroupName="app")
        self.fault("CreateLogStream", "ResourceAlreadyExistsException", logGroupName="app", logStreamName="main")
        groups = self.call("DescribeLogGroups")["logGroups"]
        self.assertEqual([g["logGroupName"] for g in groups], ["app"])
        self.assertEqual(groups[0]["logGroupClass"], "STANDARD")
        self.assertEqual(groups[0]["storedBytes"], 0)
        streams = self.call("DescribeLogStreams", logGroupName="app")["logStreams"]
        self.assertEqual([s["logStreamName"] for s in streams], ["main"])
        self.assertTrue(streams[0]["uploadSequenceToken"])
        self.fault("DescribeLogGroups", "InvalidParameterException", limit=51)
        self.fault("DescribeLogStreams", "ResourceNotFoundException", logGroupName="absent")
        self.call("DeleteLogStream", logGroupName="app", logStreamName="main")
        self.fault("GetLogEvents", "ResourceNotFoundException", logGroupName="app", logStreamName="main")

    def test_events_filters_and_paging(self):
        self.create()
        token = self.put("first", "second", "first again")["nextSequenceToken"]
        self.assertTrue(token)
        self.assertEqual(self.call("DescribeLogGroups")["logGroups"][0]["storedBytes"], 100)
        head = self.call("GetLogEvents", logGroupName="app", logStreamName="main", startFromHead=True)
        self.assertEqual([e["message"] for e in head["events"]], ["first", "second", "first again"])
        self.assertEqual(head["nextForwardToken"], "f/3")
        self.assertEqual(head["nextBackwardToken"], "b/0")
        tail = self.call("GetLogEvents", logGroupName="app", logStreamName="main", limit=1)
        self.assertEqual([e["message"] for e in tail["events"]], ["first again"])
        first_page = self.call("GetLogEvents", logGroupName="app", logStreamName="main", limit=2, startFromHead=True)
        self.assertEqual(len(first_page["events"]), 2)
        next_page = self.call("GetLogEvents", logGroupName="app", logStreamName="main", limit=2,
                              startFromHead=True, nextToken=first_page["nextForwardToken"])
        self.assertEqual([e["message"] for e in next_page["events"]], ["first again"])
        filtered = self.call("FilterLogEvents", logGroupName="app", filterPattern="first")
        self.assertEqual([e["message"] for e in filtered["events"]], ["first", "first again"])
        self.assertEqual(filtered["events"][0]["logStreamName"], "main")
        excluded = self.call("FilterLogEvents", logGroupName="app", filterPattern="first -again")
        self.assertEqual([e["message"] for e in excluded["events"]], ["first"])
        alternative = self.call("FilterLogEvents", logGroupName="app", filterPattern="?second ?missing")
        self.assertEqual([e["message"] for e in alternative["events"]], ["second"])
        self.fault("FilterLogEvents", "InvalidParameterException", logGroupName="app", filterPattern='"unterminated')
        # A narrow time window filters before paging.
        window = self.call("GetLogEvents", logGroupName="app", logStreamName="main",
                           startTime=1001, endTime=1001, startFromHead=True)
        self.assertEqual([e["message"] for e in window["events"]], ["second"])

    def test_retention_tags_and_deletion(self):
        self.create(tags={"env": "test"})
        self.assertEqual(self.call("ListTagsLogGroup", logGroupName="app")["tags"], {"env": "test"})
        self.call("TagLogGroup", logGroupName="app", tags={"team": "core"})
        self.call("UntagLogGroup", logGroupName="app", tags=["env"])
        self.assertEqual(self.call("ListTagsLogGroup", logGroupName="app")["tags"], {"team": "core"})
        arn = "arn:aws:logs:us-east-1:000000000000:log-group:app"
        self.call("TagResource", resourceArn=arn, tags={"owner": "me"})
        self.call("UntagResource", resourceArn=arn, tagKeys=["team"])
        self.assertEqual(self.call("ListTagsForResource", resourceArn=arn)["tags"], {"owner": "me"})
        self.call("AssociateKmsKey", logGroupName="app", kmsKeyId="alias/logs")
        self.assertEqual(self.call("DescribeLogGroups")["logGroups"][0]["kmsKeyId"], "alias/logs")
        self.call("DisassociateKmsKey", logGroupName="app")
        self.assertNotIn("kmsKeyId", self.call("DescribeLogGroups")["logGroups"][0])
        self.call("PutRetentionPolicy", logGroupName="app", retentionInDays=7)
        self.assertEqual(self.call("DescribeLogGroups")["logGroups"][0]["retentionInDays"], 7)
        self.call("DeleteRetentionPolicy", logGroupName="app")
        self.assertNotIn("retentionInDays", self.call("DescribeLogGroups")["logGroups"][0])
        self.call("PutLogGroupDeletionProtection", logGroupIdentifier="app", deletionProtectionEnabled=True)
        self.fault("DeleteLogGroup", "ValidationException", logGroupName="app")
        self.call("PutLogGroupDeletionProtection", logGroupIdentifier="app", deletionProtectionEnabled=False)
        self.call("DeleteLogGroup", logGroupName="app")
        self.assertEqual(self.call("DescribeLogGroups")["logGroups"], [])

    def test_regular_floci_compatibility(self):
        self.create()
        self.put("hello")
        group = self.server.api("logs", "DescribeLogGroups", {}, path="/logs/")["logGroups"][0]
        self.assertIn("createdTime", group)
        self.assertNotIn("creationTime", group)
        self.assertEqual(group["arn"], "arn:aws:logs:us-east-1:000000000000:log-group:app")
        self.assertNotIn("logGroupArn", group)
        self.assertEqual(group["storedBytes"], 0)
        stream = self.server.api("logs", "DescribeLogStreams", {"logGroupName": "app"}, path="/logs/")["logStreams"][0]
        self.assertIn("createdTime", stream)
        self.assertNotIn("creationTime", stream)
        self.assertNotIn("arn", stream)
        self.assertEqual(stream["storedBytes"], 5 + 26)
        event = self.server.api("logs", "FilterLogEvents", {
            "logGroupName": "app", "filterPattern": "hello"}, path="/logs/")["events"][0]
        self.assertNotIn("logStreamName", event)

    def test_expiry_uses_the_retention_policy(self):
        self.create()
        now = int(time.time() * 1000)
        self.call("PutLogEvents", logGroupName="app", logStreamName="main", logEvents=[
            {"timestamp": now - 10 * 86_400_000, "message": "old"},
            {"timestamp": now, "message": "new"},
        ])
        self.call("PutRetentionPolicy", logGroupName="app", retentionInDays=1)
        self.call("PutLogEvents", logGroupName="app", logStreamName="main", logEvents=[{"timestamp": now, "message": "fresh"}])
        messages = [e["message"] for e in self.call(
            "GetLogEvents", logGroupName="app", logStreamName="main", startFromHead=True)["events"]]
        self.assertNotIn("old", messages)
        self.assertIn("new", messages)
        self.assertIn("fresh", messages)
