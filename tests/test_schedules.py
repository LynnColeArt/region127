"""EventBridge scheduled-rule delivery.

Schedules are a Zig extension: Flocigo stores schedule expressions without a
scheduler, so these tests skip under parity and pin the Zig delivery
semantics instead. A delivery is sampled at most once per minute, when any
exclusive request crosses a minute bucket.
"""
import json
import os
import time
import unittest
import urllib.parse
from datetime import datetime, timezone
from pathlib import Path
from xml.etree import ElementTree as ET

from support import Case


def epoch_ms(stamp):
    """Milliseconds for an ISO timestamp without a fractional part."""
    moment = datetime.fromisoformat(stamp.replace("Z", "+00:00"))
    return int(moment.astimezone(timezone.utc).timestamp() * 1000)


class Schedules(Case):
    service = "eventbridge"

    def setUp(self):
        if os.environ.get("REGION127_PARITY"):
            self.skipTest("Scheduled-rule delivery has no Flocigo counterpart")
        super().setUp()

    def due_queue(self, name="due"):
        url = self.sqs_queue(name)
        rule = dict(EventBusName="default", Name="periodic-" + name,
                    State="ENABLED", ScheduleExpression="cron(* * * * ? *)")
        self.call("PutRule", **rule)
        self.call("PutTargets", EventBusName="default", Rule=rule["Name"],
                  Targets=[dict(Id="relay", Arn=f"arn:aws:sqs:us-east-1:000000000000:{name}")])
        return rule, url

    def sqs_queue(self, name):
        form = urllib.parse.urlencode(dict(Action="CreateQueue", QueueName=name))
        _, response = self.request("POST", "/sqs/", form, {"Content-Type": "application/x-www-form-urlencoded"})
        return ET.fromstring(response).findtext(".//{*}QueueUrl")

    def receive(self, url, seconds=0):
        form = urllib.parse.urlencode(dict(Action="ReceiveMessage", QueueUrl=url, WaitTimeSeconds=seconds))
        _, response = self.request("POST", "/sqs/", form, {"Content-Type": "application/x-www-form-urlencoded"})
        return ET.fromstring(response).findall(".//{*}Message")

    def state(self):
        snapshot = Path(self.server.tmp.name) / "region127-v1.json"
        raw = json.loads(snapshot.read_text())
        return {key: json.loads(value) for key, value in raw.items()}

    def test_delivery_matches_the_scheduled_event_shape(self):
        rule, url = self.due_queue()
        found = None
        deadline = time.monotonic() + 80
        while found is None and time.monotonic() < deadline:
            messages = self.receive(url, seconds=3)
            if messages:
                found = messages[0]
                break
            time.sleep(1)
        self.assertIsNotNone(found, "no scheduled delivery within the first minute")
        event = json.loads(found.findtext(".//{*}Body"))
        self.assertEqual(event["version"], "0")
        self.assertEqual(event["source"], "aws.events")
        self.assertEqual(event["detail-type"], "Scheduled Event")
        self.assertEqual(event["resources"],
                         [f"arn:aws:events:us-east-1:000000000000:rule/{rule['Name']}"])
        self.assertEqual(event["detail"], {})
        # The recorded bucket matches the delivered event, and the anchor
        # never sits behind the delivery.
        state = self.state()["schedule/rule/default/" + rule["Name"]]
        self.assertEqual(state["last"] * 1000, epoch_ms(event["time"]))
        self.assertGreaterEqual(state["last"], state["anchor"])

    def test_restart_keeps_the_rule_and_the_anchor(self):
        rule, _ = self.due_queue("period")
        before = self.state()["schedule/rule/default/" + rule["Name"]]
        self.server.stop()
        self.server.start()
        self.assertEqual(self.call("DescribeRule", EventBusName="default", Name=rule["Name"])["ScheduleExpression"],
                         rule["ScheduleExpression"])
        self.assertEqual(self.state()["schedule/rule/default/" + rule["Name"]], before)

    def test_invalid_expressions_are_rejected(self):
        # PutRule validation stays compatible with Flocigo's loose grammar:
        # structurally malformed or unknown-unit expressions fail there.
        for expression in ("today", "cron(*)", "cron(0 12)", "rate(0 days)",
                           "rate(1 weeks)", "rate(2 minutes) soon"):
            self.fault("PutRule", "InvalidParameterException", Name="bad-" + str(len(expression)),
                       ScheduleExpression=expression)
