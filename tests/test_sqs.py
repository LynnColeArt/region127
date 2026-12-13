import base64
import concurrent.futures
import hashlib
import json
import struct
import time
from support import Case


class Queues(Case):
    def create(self, **settings):
        attrs = {}
        for i, (name, value) in enumerate(settings.items(), 1):
            attrs[f"Attribute.{i}.Name"] = name
            attrs[f"Attribute.{i}.Value"] = value
        result = self.server.sqs("CreateQueue", QueueName="jobs", **attrs)
        self.assertIsNotNone(result.findtext("ResponseMetadata/RequestId"))
        self.url = result.findtext(".//QueueUrl")
        self.assertEqual(self.url, f"http://{self.server.host}/000000000000/jobs")

    def send(self, body, **fields):
        return self.server.sqs("SendMessage", QueueUrl=self.url, MessageBody=body, **fields)

    def receive(self, **fields):
        return self.server.sqs("ReceiveMessage", QueueUrl=self.url, **fields).findall(".//Message")

    def delete(self, receipt):
        self.server.sqs("DeleteMessage", QueueUrl=self.url, ReceiptHandle=receipt)

    def test_errors(self):
        self.server.sqs("", error="MissingAction")
        self.server.sqs("NotAnAction", error="InvalidAction")
        self.server.sqs("CreateQueue", error="MissingParameter")
        self.server.sqs("ReceiveMessage", QueueUrl="absent", error="AWS.SimpleQueueService.NonExistentQueue")
        self.create()
        self.server.sqs("SendMessage", QueueUrl=self.url, error="MissingParameter")
        self.server.sqs("DeleteMessage", QueueUrl=self.url, error="MissingParameter")

    def test_batch_visibility_receipts(self):
        self.create(VisibilityTimeout=0)
        for i in range(12):
            self.send(str(i))
        batch = self.receive(MaxNumberOfMessages=50)
        self.assertEqual([m.findtext("Body") for m in batch], list(map(str, range(10))))
        first = batch[0].findtext("ReceiptHandle")
        again = self.receive()[0]
        new = again.findtext("ReceiptHandle")
        self.assertNotEqual(first, new)
        self.assertEqual(json.loads(base64.b64decode(new + "==="))["q"], "jobs")
        attrs = {a.findtext("Name"): a.findtext("Value") for a in again.findall("Attribute")}
        self.assertEqual(attrs["ApproximateReceiveCount"], "2")
        self.assertTrue(int(attrs["SentTimestamp"]) <= int(attrs["ApproximateFirstReceiveTimestamp"]))
        self.delete(first)
        msg = self.receive(VisibilityTimeout=10)[0]
        self.assertEqual(msg.findtext("MessageId"), again.findtext("MessageId"))
        self.delete(msg.findtext("ReceiptHandle"))
        self.delete(msg.findtext("ReceiptHandle"))
        self.assertEqual(self.receive()[0].findtext("Body"), "1")

    def test_query_attribute_numbers_and_default_type(self):
        self.create()
        fields = {"MessageAttribute.Name": "overlap", "MessageAttribute..Name": "empty"}
        for index in ("missing", "0003", "4.2", "5"):
            base = f"MessageAttribute.{index}."
            fields.update({base + "Name": f"attr{index}", base + "Value.DataType": "",
                           base + "Value.StringValue": "sample"})
        sent = self.send("test", **fields)
        message = self.receive(**{"MessageAttributeName.1": "All"})[0]
        self.assertEqual([a.findtext("Name") for a in message.findall("MessageAttribute")], ["attr5"])
        self.assertEqual(message.findtext("MessageAttribute/Value/DataType"), "String")
        self.assertEqual(message.findtext("MessageAttribute/Value/StringValue"), "sample")
        self.assertEqual(message.findtext("MD5OfMessageAttributes"), sent.findtext(".//MD5OfMessageAttributes"))

    def test_message_attributes(self):
        self.create()
        fields = {"MessageAttribute.1.Name": "text", "MessageAttribute.1.Value.DataType": "String.label",
                  "MessageAttribute.1.Value.StringValue": "a+b&c",
                  "MessageAttribute.3.Name": "blob", "MessageAttribute.3.Value.DataType": "Binary",
                  "MessageAttribute.3.Value.BinaryValue": "/wA="}
        sent = self.send("hello", **fields)
        self.assertEqual(sent.findtext(".//MD5OfMessageBody"), hashlib.md5(b"hello").hexdigest())
        raw = b"".join(struct.pack(">I", len(v)) + v
                       for v in [b"blob", b"Binary", b"\xff\x00", b"text", b"String", b"a+b&c"])
        self.assertEqual(sent.findtext(".//MD5OfMessageAttributes"), hashlib.md5(raw).hexdigest())
        msg = self.receive(VisibilityTimeout=0)[0]
        self.assertEqual(msg.findtext("MD5OfMessageAttributes"), sent.findtext(".//MD5OfMessageAttributes"))
        self.assertEqual(msg.findtext("MD5OfBody"), sent.findtext(".//MD5OfMessageBody"))
        self.assertEqual(msg.findtext(".//BinaryValue"), "/wA=")
        msg = self.receive(**{"MessageAttributeName.1": "text", "AttributeName.1": "SentTimestamp"})[0]
        self.assertEqual(msg.findtext(".//StringValue"), "a+b&c")
        self.assertIsNone(msg.find(".//BinaryValue"))
        self.assertEqual([a.findtext("Name") for a in msg.findall("Attribute")], ["SentTimestamp"])

    def test_long_poll(self):
        self.create(DelaySeconds=1)
        self.send("delayed")
        self.assertFalse(self.receive())
        with concurrent.futures.ThreadPoolExecutor(1) as pool:
            future = pool.submit(self.receive, WaitTimeSeconds=3)
            time.sleep(.08)
            self.assertFalse(future.done())
            self.send("now", DelaySeconds=0)
            self.assertEqual(future.result(timeout=1)[0].findtext("Body"), "now")
        self.assertEqual(self.receive(WaitTimeSeconds=2, VisibilityTimeout=1)[0].findtext("Body"), "delayed")
        self.assertFalse(self.receive())
        msg = self.receive(WaitTimeSeconds=2)[0]
        self.assertEqual(msg.findtext("Body"), "delayed")
        self.delete(msg.findtext("ReceiptHandle"))
        self.assertFalse(self.receive())
