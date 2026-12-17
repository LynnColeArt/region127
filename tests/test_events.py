import json
import os

from support import Case


class Events(Case):
    service = "eventbridge"

    def test_buses(self):
        default = self.call("DescribeEventBus")
        self.assertEqual(default["Name"], "default")
        self.assertIn("CreationTime", default)
        self.fault("DeleteEventBus", "InvalidOperationException", Name="default")
        for name in ("test-b", "test-a", "test-c", "other"):
            arn = self.call("CreateEventBus", Name=name)["EventBusArn"]
            self.assertEqual(arn, "arn:aws:events:us-east-1:000000000000:event-bus/" + name)
            self.assertEqual(self.call("DescribeEventBus", Name=name)["Arn"], arn)
        self.fault("CreateEventBus", "ResourceAlreadyExistsException", Name="test-a")
        self.fault("CreateEventBus", "InvalidParameterException", Name="bad space")
        p1 = self.call("ListEventBuses", NamePrefix="test-", Limit=2)
        p2 = self.call("ListEventBuses", NamePrefix="test-", Limit=2, NextToken=p1["NextToken"])
        self.assertNotIn("NextToken", p2)
        self.assertEqual([b["Name"] for b in p1["EventBuses"] + p2["EventBuses"]], ["test-a", "test-b", "test-c"])
        self.fault("ListEventBuses", "InvalidNextTokenException", NextToken="!!!")
        self.call("DeleteEventBus", Name="test-b")
        self.fault("DescribeEventBus", "ResourceNotFoundException", Name="test-b")

    def test_restart_keeps_buses_and_rules(self):
        self.call("CreateEventBus", Name="team")
        rule = dict(EventBusName="team", Name="change")
        self.call("PutRule", **rule, EventPattern='{"source":["app"]}', State="DISABLED")
        listing = dict(EventBusName="team", Rule="change")
        self.call("PutTargets", **listing,
                  Targets=[dict(Id="queue", Arn="arn:aws:sqs:us-east-1:000000000000:jobs")])
        self.assertEqual(len(self.call("ListTargetsByRule", **listing)["Targets"]), 1)
        self.server.stop()
        self.server.start()
        self.assertEqual(self.call("DescribeEventBus", Name="team")["Name"], "team")
        self.assertEqual(self.call("DescribeRule", **rule)["State"], "DISABLED")
        if os.environ.get("REGION127_PARITY"):
            # Rule targets stay volatile on Flocigo. The restart rows for the
            # Zig extension belong to the Zig-only suites; parity compares
            # both servers, so the divergent request runs on neither leg.
            self.skipTest("target persistence is Zig-only")
        self.assertEqual(self.call("ListTargetsByRule", **listing)["Targets"],
                         [dict(Id="queue", Arn="arn:aws:sqs:us-east-1:000000000000:jobs")])

    def test_rule_lifecycle(self):
        for name in ["org", "org/sub"]:
            self.call("CreateEventBus", Name=name)
            for n in ("r1", "r2"):
                rule = dict(EventBusName=name, Name=n)
                arn = self.call("PutRule", State="DISABLED", ScheduleExpression="rate(1 hour)", **rule)["RuleArn"]
                self.assertEqual(arn, f"arn:aws:events:us-east-1:000000000000:rule/{name}/{n}")
                self.call("PutRule", EventPattern='{"source":["foo"]}', **rule)
                state = self.call("DescribeRule", **rule)
                self.assertNotIn("ScheduleExpression", state)
                self.assertEqual(state["State"], "DISABLED")
                self.call("EnableRule", **rule)
                self.assertEqual(self.call("DescribeRule", **rule)["State"], "ENABLED")
                self.call("DisableRule", **rule)
            p1 = self.call("ListRules", EventBusName=name, Limit=1)
            self.assertEqual(p1["Rules"][0]["Name"], "r1")
            self.assertEqual(self.call("ListRules", EventBusName=name, NextToken=p1["NextToken"])["Rules"][0]["Name"], "r2")
        self.call("DeleteEventBus", Name="org")
        self.assertEqual(len(self.call("ListRules", EventBusName="org/sub")["Rules"]), 2)
        self.call("DeleteRule", EventBusName="org/sub", Name="r1")
        self.fault("DescribeRule", "ResourceNotFoundException", EventBusName="org/sub", Name="r1")
        self.fault("PutRule", "InvalidParameterException", Name="empty")
        self.fault("PutRule", "InvalidParameterException", Name="bad", ScheduleExpression="rate(2 hour)")
        self.fault("PutRule", "InvalidEventPatternException", Name="invalid", EventPattern='{"unknown":["x"]}')

    def test_pattern_operators(self):
        event = dict(source="demo.app", detail={"who": "Alice", "n": 10, "active": True, "x": None})
        cases = [
            ({}, True),
            ({"source": ["other", "demo.app"]}, True),
            ({"detail": {"who": {"wildcard": "A*?e"}}}, True),
            ({"detail": {"who": [{"equalIgnoreCase": "ALICE"}]}}, True),
            ({"detail": {"who": [{"anything-but": [{"prefix": "Ali"}]}]}}, False),
            ({"detail": {"who": {"suffix": "ce"}, "n": {"numeric": [">=", 10, "<", 11]}}}, True),
            ({"detail": {"n": [{"numeric": ["<", 10]}]}}, False),
            ({"detail": {"x": {"exists": True}, "y": {"exists": False}}}, True),
            ({"$or": [{"source": ["test"]}, {"detail": {"active": [True]}}]}, True),
            ({"source": [{"prefix": "other"}]}, False),
        ]
        for pattern, expected in cases:
            with self.subTest(pattern=pattern):
                self.assertEqual(self.call("TestEventPattern", EventPattern=json.dumps(pattern), Event=json.dumps(event)),
                                 {"Event": expected})
        for pattern in ("[]", "not-json", '{"unknown":[]}', '{"detail":{"n":{"numeric":["<"]}}}'):
            self.fault("TestEventPattern", "InvalidEventPatternException", EventPattern=pattern, Event="{}")

    def test_unicode_case_folding_and_rule_document_errors(self):
        for pattern, source, expected in [
            ("Äpfel", "äPFEL", True), ("Kelvin", "kelvin", True), ("σ", "ς", True),
            ("Straße", "STRAẞE", True), ("Straße", "STRASSE", False),
            ("é", "e\u0301", False), ("𐐀", "𐐨", True), ("café", "cafe", False),
        ]:
            self.assertEqual(self.call("TestEventPattern",
                                       EventPattern=json.dumps({"source": [{"equalIgnoreCase": pattern}]}),
                                       Event=json.dumps({"source": source})), {"Event": expected})
        for value in ("[]", "1", "null", "[invalid"):
            self.fault("PutRule", "InvalidEventPatternException", Name="bad", EventPattern=value)
        self.assertFalse(self.call("ListRules")["Rules"])

    def test_targets(self):
        self.call("PutRule", Name="changes", EventPattern='{"source":["app"]}')
        targets = [dict(Id=str(i), Arn="arn:aws:sqs:us-east-1:000000000000:q") for i in range(6)]
        args = dict(Rule="changes")
        self.assertEqual(self.call("PutTargets", Targets=targets[:3] + targets[:1], **args),
                         dict(FailedEntryCount=0, FailedEntries=[]))
        self.fault("PutTargets", "LimitExceededException", Targets=targets[3:], **args)
        page = self.call("ListTargetsByRule", Limit=2, **args)
        self.assertEqual(page["Targets"], targets[:2])
        next_page = self.call("ListTargetsByRule", NextToken=page["NextToken"], **args)
        self.assertEqual(next_page["Targets"], [targets[2]])
        changed = dict(targets[0], InputPath="$.detail")
        res = self.call("PutTargets", Targets=[changed, dict(targets[1], Input="oops"),
                                               dict(targets[2], InputPath="bad")], **args)
        self.assertEqual(res["FailedEntryCount"], 2)
        self.assertEqual([e["TargetId"] for e in res["FailedEntries"]], ["1", "2"])
        removed = self.call("RemoveTargets", Ids=["1", "2", "missing"], **args)
        self.assertEqual(removed["FailedEntryCount"], 1)
        self.assertEqual(removed["FailedEntries"][0]["ErrorCode"], "ResourceNotFoundException")
        self.assertEqual(self.call("ListTargetsByRule", **args)["Targets"], [changed])
        self.fault("ListTargetsByRule", "ResourceNotFoundException", Rule="absent")

    def test_ingress(self):
        entry = dict(Source="svc", DetailType="created", Detail='{"n":1}', Time="2026-01-02T03:04:05Z")
        self.fault("PutEvents", "ValidationException", Entries=[])
        self.fault("PutEvents", "TotalEntriesLimitExceededException", Entries=[entry] * 11)
        self.fault("PutEvents", "ValidationException", Entries=[entry, {}])
        self.fault("PutEvents", "ValidationException", Entries=[dict(entry, Time="invalid")])
        res = self.call("PutEvents", Entries=[entry, dict(entry, Source="bad source"), dict(entry, Time=0, Detail="bad"),
                                              dict(entry, EventBusName="missing")])
        self.assertEqual(res["FailedEntryCount"], 3)
        self.assertIn("EventId", res["Entries"][0])
        self.assertEqual([e["ErrorCode"] for e in res["Entries"][1:]], ["InvalidParameterException"] * 2 +
                         ["ResourceNotFoundException"])
