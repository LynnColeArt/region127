"""Compare valid empty requests, missing required fields and unknown targets."""
import json
from operations import REQUIRED
from support import Case, TARGETS


# The Go handlers use these defaults on a fresh server. A few operations
# legitimately accept an empty request (listing collections, for example).
DEFAULT = {
    "ddb": "ValidationException",
    "eventbridge": "ValidationException",
    "kinesis": "ResourceNotFoundException",
    "sfn": "ExecutionDoesNotExist",
    "s3vectors": "ResourceNotFoundException",
}
EXCEPTIONS = {
    "ddb": {"UnknownOp": "UnknownOperationException"},
    "eventbridge": {
        "CreateEventBus": "InvalidParameterException", "DeleteEventBus": "InvalidParameterException",
        "PutRule": "InvalidParameterException", "DeleteRule": "ResourceNotFoundException",
        "DescribeRule": "ResourceNotFoundException", "DisableRule": "ResourceNotFoundException",
        "EnableRule": "ResourceNotFoundException", "UnknownOp": "UnknownOperationException",
        "DescribeEventBus": None, "ListEventBuses": None, "ListRules": None,
    },
    "kinesis": {
        "CreateStream": "InvalidArgumentException", "GetRecords": "ExpiredIteratorException",
        "ListStreams": None, "MergeShards": None, "SplitShard": None,
    },
    "sfn": {
        "CreateStateMachine": "InvalidDefinition", "UnknownOp": "InvalidDefinition",
        "DeleteStateMachine": None, "ListExecutions": None, "ListStateMachines": None,
    },
    "s3vectors": {
        "CreateVectorBucket": "ValidationException", "CreateVectorIndex": "ValidationException",
        "DeleteVectors": "ValidationException", "PutVectors": "ValidationException",
        "QueryVectors": "ValidationException", "SearchVectors": "ValidationException",
        "UnknownOp": "UnknownOperationException", "ListVectorBuckets": None,
    },
}


class EmptyRequests(Case):
    def test_empty_request_and_unknown_operation(self):
        for service in TARGETS:
            for op in [*REQUIRED[service].split(), "UnknownOp"]:
                with self.subTest(service=service, operation=op):
                    error = EXCEPTIONS[service].get(op, DEFAULT[service])
                    if not error:
                        self.server.api(service, op)
                        continue
                    status = 404 if service == "s3vectors" and error == "ResourceNotFoundException" else 400
                    doc = self.server.api(service, op, status=status, error=error)
                    if "message" in doc:
                        self.assertIsInstance(doc["message"], str)

    def test_missing_and_unknown_targets(self):
        for service, target in TARGETS.items():
            for method, body in (("POST", "{}"), ("POST", "{"), ("GET", None)):
                headers = {"Content-Type": "application/x-amz-json-1.0"}
                if body != "{}":
                    headers["X-Amz-Target"] = target + ".UnknownOp"
                with self.subTest(service=service, method=method, body=body):
                    _, data = self.request(method, f"/{service}/", body, headers, status=400)
                    self.assertTrue(json.loads(data)["__type"])
