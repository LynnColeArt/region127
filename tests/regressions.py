"""Checks for deliberate corrections to edge cases in the Go server."""
from pathlib import Path
from support import Case


class Regressions(Case):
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
        target = Path(self.server.tmp.name) / "flocizig-v1.json"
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
