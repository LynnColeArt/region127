# An operation must actually return a successful response in the shared tests.
REQUIRED = {
    "ddb": "CreateTable DeleteItem GetItem PutItem Query TransactGetItems TransactWriteItems UpdateItem",
    "eventbridge": """CreateEventBus DeleteEventBus DeleteRule DescribeEventBus DescribeRule DisableRule EnableRule
        ListEventBuses ListRules ListTargetsByRule PutEvents PutRule PutTargets RemoveTargets TestEventPattern""",
    "kinesis": """CreateStream DecreaseStreamRetentionPeriod DeleteStream DescribeStream DescribeStreamSummary GetRecords
        GetShardIterator IncreaseStreamRetentionPeriod ListShards ListStreams MergeShards PutRecord PutRecords
        SplitShard UpdateShardCount""",
    "sfn": """CreateStateMachine DeleteStateMachine DescribeExecution DescribeStateMachine ListExecutions
        ListStateMachines StartExecution StopExecution""",
    "lambda": "CreateFunction DeleteFunction GetFunction DownloadCode Invoke ListFunctions",
    "s3vectors": """CreateVectorBucket CreateVectorIndex DeleteVectorBucket DeleteVectorIndex DeleteVectors GetVectorBucket
        GetVectorIndex GetVectors ListVectorBuckets ListVectorIndexes ListVectors PutVectors QueryVectors SearchVectors""",
    "sqs": "CreateQueue DeleteMessage ReceiveMessage SendMessage",
    "s3": """CreateBucket HeadBucket DeleteBucket ListObjects ListObjectsV2 PutObject CopyObject GetObject
        HeadObject DeleteObject DeleteObjects GetBucketAcl PutBucketAcl PutObjectAcl GetObjectAcl GetBucketLocation GetBucketVersioning
        PutBucketVersioning GetBucketTagging PutBucketTagging DeleteBucketTagging GetObjectTagging PutObjectTagging
        DeleteObjectTagging CreateMultipartUpload UploadPart UploadPartCopy ListParts ListMultipartUploads
        CompleteMultipartUpload AbortMultipartUpload""",
}
