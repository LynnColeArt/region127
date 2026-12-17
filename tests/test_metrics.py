import os
import urllib.parse
import xml.etree.ElementTree as ET

from support import Case

DIMENSIONS = [{"Name": "Env", "Value": "test"}]


class Metrics(Case):
    service = "metrics"

    def setUp(self):
        if os.environ.get("REGION127_PARITY"):
            self.skipTest("CloudWatch Metrics has no Flocigo counterpart")
        super().setUp()

    def query(self, action, status=200, **params):
        params.update(Action=action, Version="2010-08-01")
        _, data = self.request("POST", "/", urllib.parse.urlencode(params),
                               {"Content-Type": "application/x-www-form-urlencoded"}, status=status)
        doc = ET.fromstring(data)
        for node in doc.iter():
            node.tag = node.tag.split("}")[-1]
        return doc

    def test_datapoints_statistics_and_metric_data(self):
        self.call("PutMetricData", Namespace="App", MetricData=[
            {"MetricName": "Latency", "Value": 2, "Unit": "Count", "Timestamp": 120, "Dimensions": DIMENSIONS},
            {"MetricName": "Latency", "Value": 4, "Unit": "Count", "Timestamp": 180, "Dimensions": DIMENSIONS},
        ])
        metrics = self.call("ListMetrics", Namespace="App")["Metrics"]
        self.assertEqual(metrics, [{"Namespace": "App", "MetricName": "Latency", "Dimensions": DIMENSIONS}])
        stats = self.call("GetMetricStatistics", Namespace="App", MetricName="Latency",
                          Dimensions=DIMENSIONS, Period=120, StartTime=0, EndTime=9999999999,
                          Statistics=["Average", "Sum", "Minimum", "Maximum", "SampleCount"])
        point = stats["Datapoints"][0]
        self.assertEqual(point["Timestamp"], 120)
        self.assertEqual((point["Average"], point["Sum"], point["Minimum"], point["Maximum"], point["SampleCount"]),
                         (3, 6, 2, 4, 2))
        self.assertEqual(point["Unit"], "Count")
        data = self.call("GetMetricData", StartTime=0, EndTime=9999999999, MetricDataQueries=[{
            "Id": "m1",
            "MetricStat": {"Metric": {"Namespace": "App", "MetricName": "Latency", "Dimensions": DIMENSIONS},
                           "Period": 120, "Stat": "Average"},
        }])["MetricDataResults"][0]
        self.assertEqual(data["Id"], "m1")
        self.assertEqual(data["StatusCode"], "Complete")
        self.assertEqual(data["Values"], [3])
        self.assertEqual(data["Timestamps"], [120])

    def test_alarms_and_tags(self):
        self.call("PutMetricAlarm", AlarmName="high", AlarmDescription="latency", MetricName="Latency",
                  Namespace="App", Statistic="Average", Period=60, EvaluationPeriods=1,
                  DatapointsToAlarm=1, Threshold=3, ComparisonOperator="GreaterThanThreshold",
                  TreatMissingData="missing", Dimensions=DIMENSIONS,
                  AlarmActions=["arn:aws:sns:us-east-1:000000000000:alerts"],
                  Tags=[{"Key": "team", "Value": "core"}])
        alarm = self.call("DescribeAlarms")["MetricAlarms"][0]
        self.assertEqual(alarm["AlarmName"], "high")
        self.assertEqual(alarm["StateValue"], "INSUFFICIENT_DATA")
        self.assertEqual(alarm["AlarmArn"], "arn:aws:cloudwatch:us-east-1:000000000000:alarm:high")
        self.call("SetAlarmState", AlarmName="high", StateValue="ALARM", StateReason="threshold crossed",
                  StateReasonData='{"threshold":3}')
        alarm = self.call("DescribeAlarms", AlarmNames=["high"])["MetricAlarms"][0]
        self.assertEqual((alarm["StateValue"], alarm["StateReason"]), ("ALARM", "threshold crossed"))
        arn = alarm["AlarmArn"]
        self.assertEqual(self.call("ListTagsForResource", ResourceARN=arn)["Tags"], [{"Key": "team", "Value": "core"}])
        self.call("TagResource", ResourceARN=arn, Tags=[{"Key": "owner", "Value": "me"}])
        self.assertEqual(self.call("ListTagsForResource", ResourceARN=arn)["Tags"],
                         [{"Key": "team", "Value": "core"}, {"Key": "owner", "Value": "me"}])
        self.call("UntagResource", ResourceARN=arn, TagKeys=["team"])
        self.assertEqual(self.call("ListTagsForResource", ResourceARN=arn)["Tags"], [{"Key": "owner", "Value": "me"}])
        self.call("DeleteAlarms", AlarmNames=["high"])
        self.assertEqual(self.call("DescribeAlarms")["MetricAlarms"], [])

    def test_query_protocol(self):
        self.query("PutMetricData", Namespace="QueryApp",
                   **{"MetricData.member.1.MetricName": "Calls", "MetricData.member.1.Value": "7",
                      "MetricData.member.1.Unit": "Count", "MetricData.member.1.Timestamp": "2026-01-01T00:00:00Z"})
        doc = self.query("ListMetrics", Namespace="QueryApp")
        self.assertEqual(doc.findtext("ListMetricsResult/Metrics/member/MetricName"), "Calls")
        doc = self.query("GetMetricStatistics", Namespace="QueryApp", MetricName="Calls", Period="60",
                         StartTime="2025-12-31T00:00:00Z", EndTime="2026-01-02T00:00:00Z",
                         **{"Statistics.member.1": "Average"})
        self.assertEqual(doc.findtext("GetMetricStatisticsResult/Datapoints/member/Average"), "7.0")
        self.query("PutMetricAlarm", AlarmName="qhigh", MetricName="Calls", Namespace="QueryApp",
                   Statistic="Average", Period="60", EvaluationPeriods="1", Threshold="5",
                   ComparisonOperator="GreaterThanThreshold")
        doc = self.query("DescribeAlarms", **{"AlarmNames.member.1": "qhigh"})
        self.assertEqual(doc.findtext("DescribeAlarmsResult/MetricAlarms/member/AlarmName"), "qhigh")
        self.query("DeleteAlarms", **{"AlarmNames.member.1": "qhigh"})
        doc = self.query("DescribeAlarms")
        self.assertIsNone(doc.find("DescribeAlarmsResult/MetricAlarms/member"))

    def test_errors(self):
        self.fault("PutMetricData", "InvalidParameterValue", Namespace="App", MetricData=[])
        self.server.api("metrics", "UnknownOp", {}, status=400, error="UnknownOperationException")
        doc = self.query("NoSuchAction", status=400)
        self.assertEqual(doc.findtext("Error/Code"), "UnsupportedOperation")
