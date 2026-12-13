"""Features in the Flocigo documentation or library outside cmd/floci."""
from concurrent.futures import ThreadPoolExecutor
import time
from support import Case


class QueueAdministration(Case):
    def test_filter_and_paging(self):
        sqs = self.server.sqs
        for name in ("job-2", "job-1", "other"):
            sqs("CreateQueue", QueueName=name)
        first = sqs("ListQueues", QueueNamePrefix="job-", MaxResults=1)
        self.assertTrue(first.findtext(".//QueueUrl").endswith("/job-1"))
        second = sqs("ListQueues", QueueNamePrefix="job-", MaxResults=1, NextToken=first.findtext(".//NextToken"))
        self.assertTrue(second.findtext(".//QueueUrl").endswith("/job-2"))
        self.assertIsNone(second.findtext(".//NextToken"))
        url = sqs("GetQueueUrl", QueueName="other").findtext(".//QueueUrl")
        sqs("DeleteQueue", QueueUrl=url)
        sqs("GetQueueUrl", QueueName="other", error="AWS.SimpleQueueService.NonExistentQueue")

    def test_configuration_and_counts(self):
        sqs = self.server.sqs
        url = sqs("CreateQueue", QueueName="work").findtext(".//QueueUrl")
        sqs("SetQueueAttributes", QueueUrl=url, **{"Attribute.1.Name": "VisibilityTimeout", "Attribute.1.Value": "8"})
        def attrs():
            doc = sqs("GetQueueAttributes", QueueUrl=url, **{"AttributeName.1": "All"})
            return {a.findtext("Name"): a.findtext("Value") for a in doc.findall(".//Attribute")}
        self.assertEqual(attrs()["QueueArn"], "arn:aws:sqs:us-east-1:000000000000:work")
        self.assertEqual(attrs()["VisibilityTimeout"], "8")
        sqs("GetQueueAttributes", QueueUrl=url, error="InvalidAttributeName", **{"AttributeName.1": "x"})
        sqs("SendMessage", QueueUrl=url, MessageBody="later", DelaySeconds=50)
        sqs("SendMessage", QueueUrl=url, MessageBody="now")
        receipt = sqs("ReceiveMessage", QueueUrl=url).findtext(".//ReceiptHandle")
        self.assertEqual(attrs()["ApproximateNumberOfMessages"], "0")
        self.assertEqual(attrs()["ApproximateNumberOfMessagesDelayed"], "1")
        self.assertEqual(attrs()["ApproximateNumberOfMessagesNotVisible"], "1")
        sqs("ChangeMessageVisibility", QueueUrl=url, ReceiptHandle=receipt, VisibilityTimeout=0)
        self.assertEqual(attrs()["ApproximateNumberOfMessages"], "1")
        sqs("PurgeQueue", QueueUrl=url)
        self.assertEqual(attrs()["ApproximateNumberOfMessagesDelayed"], "0")
        self.assertEqual(attrs()["ApproximateNumberOfMessages"], "0")
        sqs("ChangeMessageVisibility", QueueUrl=url, ReceiptHandle=receipt, VisibilityTimeout=0,
            error="ReceiptHandleIsInvalid")

    def test_removing_queue_wakes_pollers(self):
        sqs = self.server.sqs
        url = sqs("CreateQueue", QueueName="work").findtext(".//QueueUrl")
        with ThreadPoolExecutor(1) as pool:
            future = pool.submit(sqs, "ReceiveMessage", QueueUrl=url, WaitTimeSeconds=4,
                                 error="AWS.SimpleQueueService.NonExistentQueue")
            time.sleep(.05)
            self.assertFalse(future.done())
            sqs("DeleteQueue", QueueUrl=url)
            future.result(timeout=1)
