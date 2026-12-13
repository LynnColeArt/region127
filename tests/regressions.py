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
