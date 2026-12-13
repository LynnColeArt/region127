import base64
import json
from support import Case


class Kinesis(Case):
    service = "kinesis"

    def test_lifecycle(self):
        self.fault("CreateStream", "InvalidArgumentException", StreamName="bad/name")
        self.fault("CreateStream", "InvalidArgumentException", StreamName="big", ShardCount=1001)
        self.call("CreateStream", StreamName="demo", ShardCount=3)
        self.fault("CreateStream", "ResourceInUseException", StreamName="demo")
        self.assertEqual(self.call("ListStreams"), {"HasMoreStreams": False, "StreamNames": ["demo"]})
        info = self.call("DescribeStream", StreamName="demo")["StreamDescription"]
        self.assertEqual(info["StreamARN"], "arn:aws:kinesis:us-east-1:000000000000:stream/demo")
        self.assertEqual(info["StreamModeDetails"], {"StreamMode": "PROVISIONED"})
        self.assertEqual(info["StreamStatus"], "ACTIVE")
        self.assertEqual(info["RetentionPeriodHours"], 24)
        self.assertFalse(info["HasMoreShards"])
        self.assertEqual(self.call("DescribeStreamSummary", StreamName="demo")["StreamDescriptionSummary"], info)
        self.assertEqual(self.call("ListShards", StreamName="demo"), {"Shards": info["Shards"], "NextToken": ""})
        self.assertEqual(len(info["Shards"]), 3)
        self.assertEqual(info["Shards"][-1]["HashKeyRange"]["EndingHashKey"], -1)
        self.assertEqual(info["Shards"][0]["SequenceNumberRange"],
                         {"StartingSequenceNumber": "1", "EndingSequenceNumber": ""})
        for op, n in [("IncreaseStreamRetentionPeriod", 72), ("DecreaseStreamRetentionPeriod", 24)]:
            self.call(op, StreamName="demo", RetentionPeriodHours=n)
            self.assertEqual(self.call("DescribeStream", StreamName="demo")["StreamDescription"]["RetentionPeriodHours"], n)
        shard_id = info["Shards"][0]["ShardId"]
        self.assertEqual(self.call("SplitShard", StreamName="demo", ShardId=shard_id), {"ShardId": shard_id})
        self.assertEqual(self.call("MergeShards", StreamName="demo"), {})
        self.assertEqual(self.call("UpdateShardCount", StreamName="demo", TargetShardCount=6), {"CurrentShardCount": 3})
        self.call("DeleteStream", StreamName="demo")
        self.fault("DescribeStream", "ResourceNotFoundException", StreamName="demo")

    def test_truncate_wire_numbers_and_resume_iterator(self):
        name = "sample"
        self.call("CreateStream", StreamName=name, ShardCount=2.75)
        self.call("IncreaseStreamRetentionPeriod", StreamName=name, RetentionPeriodHours=49.75)
        stream = self.call("DescribeStream", StreamName=name)["StreamDescription"]
        self.assertEqual(len(stream["Shards"]), 2)
        self.assertEqual(stream["RetentionPeriodHours"], 49)
        for text in ("first", "second", "third"):
            self.call("PutRecord", StreamName=name, Data=text, PartitionKey="p")
        iterator = self.call("GetShardIterator", StreamName=name, ShardId=stream["Shards"][0]["ShardId"],
                             ShardIteratorType="TRIM_HORIZON")["ShardIterator"]
        first = self.call("GetRecords", ShardIterator=iterator, Limit=1.9)
        self.assertEqual(len(first["Records"]), 1)
        page = self.call("GetRecords", ShardIterator=first["ShardIterator"])
        self.assertEqual([base64.b64decode(r["Data"]) for r in page["Records"]], [b"second", b"third"])

    def test_records(self):
        self.call("CreateStream", StreamName="logs", ShardCount=2)
        first = self.call("PutRecord", StreamName="logs", Data="a", PartitionKey="one")
        shard = "shardId-000000000000"
        self.assertEqual(first, {"SequenceNumber": "00000000000000000002", "ShardId": shard})

        def iterator(kind, **fields):
            return self.call("GetShardIterator", StreamName="logs", ShardId=shard, ShardIteratorType=kind,
                             **fields)["ShardIterator"]

        latest = iterator("LATEST")
        self.assertEqual(json.loads(base64.b64decode(latest)), dict(v=1, s="logs", h=shard, e=1))
        batch = self.call("PutRecords", StreamName="logs",
                          Records=[dict(Data="b", PartitionKey="two"), dict(Data="c", PartitionKey="three")])
        self.assertEqual(batch["FailedRecordCount"], 0)
        self.assertEqual(batch["Records"][-1], dict(SequenceNumber="00000000000000000004", ShardId=shard, ErrorCode=""))
        seq = batch["Records"][0]["SequenceNumber"]
        self.assertEqual(iterator("AT_SEQUENCE_NUMBER", StartingSequenceNumber=seq), latest)
        got = self.call("GetRecords", ShardIterator=latest, Limit=1)
        self.assertEqual(got["Records"], [dict(Data="Yg==", SequenceNumber=seq, PartitionKey="two",
                                               ApproximateArrivalTimestamp=0)])
        self.assertEqual(got["ShardIterator"], iterator("AFTER_SEQUENCE_NUMBER", StartingSequenceNumber=seq))
        self.assertEqual(self.call("GetRecords", ShardIterator=got["ShardIterator"])["Records"][0]["Data"], "Yw==")
        self.assertEqual(len(self.call("GetRecords", ShardIterator=iterator("TRIM_HORIZON"))["Records"]), 3)
        self.fault("GetShardIterator", "InvalidArgumentException", StreamName="logs", ShardId="no")
        self.fault("GetShardIterator", "InvalidArgumentException", StreamName="logs", ShardId=shard,
                   ShardIteratorType="bogus")
        self.fault("GetRecords", "ExpiredIteratorException", ShardIterator="bad!")
        self.call("DeleteStream", StreamName="logs")
        self.fault("GetRecords", "ExpiredIteratorException", ShardIterator=latest)
