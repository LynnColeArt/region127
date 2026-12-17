# Functional coverage

The reference is the [Flocigo](https://github.com/LynnColeArt/flocigo) executable built from local revision `2eb62ee`. See the [reference checkout requirements](README.md#compare-with-flocigo). Its router mounts eight services. Region 127 mounts those eight and adds CloudWatch Logs and Metrics, modeled on Floci. We compare observable behavior against the Flocigo binary and separately test the Zig library, the CloudWatch services and SDK extensions. Floci Java supplies a performance comparison for overlapping features. Its wider service catalog is outside this port.

## Shared HTTP contract

The [matrix](tests/operations.py) requires each of the **101 operation names** below to succeed on both servers. It counts `QueryVectors` as an alias and the local Lambda code download as one route. It also includes the simple ACL endpoints. A successful request here establishes support for the exercised behavior. It does not imply full AWS semantics for that API.

| Service | Names | Required operations |
| --- | ---: | --- |
| S3 | 31 | `CreateBucket`, `HeadBucket`, `DeleteBucket`, `ListObjects`, `ListObjectsV2`, `PutObject`, `CopyObject`, `GetObject`, `HeadObject`, `DeleteObject`, `DeleteObjects`, `GetBucketAcl`, `PutBucketAcl`, `PutObjectAcl`, `GetObjectAcl`, `GetBucketLocation`, `GetBucketVersioning`, `PutBucketVersioning`, `GetBucketTagging`, `PutBucketTagging`, `DeleteBucketTagging`, `GetObjectTagging`, `PutObjectTagging`, `DeleteObjectTagging`, `CreateMultipartUpload`, `UploadPart`, `UploadPartCopy`, `ListParts`, `ListMultipartUploads`, `CompleteMultipartUpload`, `AbortMultipartUpload` |
| SQS | 4 | `CreateQueue`, `DeleteMessage`, `ReceiveMessage`, `SendMessage` |
| DynamoDB | 8 | `CreateTable`, `DeleteItem`, `GetItem`, `PutItem`, `Query`, `TransactGetItems`, `TransactWriteItems`, `UpdateItem` |
| EventBridge | 15 | `CreateEventBus`, `DeleteEventBus`, `DeleteRule`, `DescribeEventBus`, `DescribeRule`, `DisableRule`, `EnableRule`, `ListEventBuses`, `ListRules`, `ListTargetsByRule`, `PutEvents`, `PutRule`, `PutTargets`, `RemoveTargets`, `TestEventPattern` |
| Kinesis | 15 | `CreateStream`, `DecreaseStreamRetentionPeriod`, `DeleteStream`, `DescribeStream`, `DescribeStreamSummary`, `GetRecords`, `GetShardIterator`, `IncreaseStreamRetentionPeriod`, `ListShards`, `ListStreams`, `MergeShards`, `PutRecord`, `PutRecords`, `SplitShard`, `UpdateShardCount` |
| Step Functions | 8 | `CreateStateMachine`, `DeleteStateMachine`, `DescribeExecution`, `DescribeStateMachine`, `ListExecutions`, `ListStateMachines`, `StartExecution`, `StopExecution` |
| S3 Vectors | 14 | `CreateVectorBucket`, `CreateVectorIndex`, `DeleteVectorBucket`, `DeleteVectorIndex`, `DeleteVectors`, `GetVectorBucket`, `GetVectorIndex`, `GetVectors`, `ListVectorBuckets`, `ListVectorIndexes`, `ListVectors`, `PutVectors`, `QueryVectors`, `SearchVectors` |
| Lambda | 6 | `CreateFunction`, `DeleteFunction`, `GetFunction`, `DownloadCode`, `Invoke`, `ListFunctions` |

The same **56 shared scenarios** produced **1,435 matched responses from each server** per build mode. This includes happy paths, errors, empty JSON requests, paging, restarts, timeouts and asynchronous work. [The differential test](tests/parity.py) starts fresh processes, checks fixture assertions and compares the response records within each test.

- It compares service, operation, method, HTTP status, application headers and decoded bodies. Generated identifiers, clocks, host addresses, temporary filenames and opaque tokens are normalized. Tests use returned handles to fetch subsequent pages, read messages or finish uploads.
- JSON object field order is immaterial. The comparison decodes embedded JSON in selected fields and rounds floating-point responses to six decimal places. XML comparison uses local element names and values, preserving repeated-element order. It ignores namespace spelling, attributes and the order between unrelated siblings.
- Other payloads compare by byte length and SHA-256. For Lambda output containing the generated request ID, the fixture checks the actual value before normalization. Timeout log text can vary by host.
- Transport headers such as `Date` and `Content-Length` are excluded from the cross-server comparison. [Transport tests](tests/transport.py) separately cover byte framing, pipelining, keep-alive, deadlines and invalid requests. Concurrent completions can arrive in a different order, so the comparison uses counts of records per test.
- A few behaviors are deliberate Zig extensions with no Flocigo counterpart: durable S3 and rule targets, and scheduled-rule delivery. The shared tests omit those restart rows symmetrically while parity runs (the `REGION127_PARITY` skip) and the Zig-only suites, listed in [the verification table](#verification), pin them.

Two [client workflows](tests/test_workflow.py) exercise shared state in a single process. One publishes an object through all eight services, uses the same resource name in each and verifies which data persists across restart. The client relays a matching event to SQS. It decodes the Step Functions output and serializes that JSON with sorted keys before requiring a byte-exact Kinesis round trip. The other applies 256 generated writes, reads, copies and deletes to S3 and a DynamoDB catalog. It checks the results against an independent model, including the two different sort orders, paged queries and a rejected self-copy.

## Additional paired requests

The [edge cases](tests/edge_cases.py) exercise all eight services in a separate set of processes. They include unusual object keys, range limits, queue attributes, iterator types, event filters, vector projections, function metadata and workflow branches. This run checks each request against its counterpart in sequence. Some requests also occur in the shared scenarios.

Of **626 responses per server**, **608 matched** under the same normalization. For the other **18**, the test requires the following specific status and decoded body from each implementation. These differences are all in DynamoDB. None is counted as an equal response.

| Cases | Operation | Flocigo | Region 127 |
| ---: | --- | --- | --- |
| 3 | GetItem on list or map paths | Omits nested fields | Returns selected nested values |
| 2 | PutItem with a nested existence condition | ConditionalCheckFailedException | Recognizes existing nested fields |
| 5 | PutItem with a malformed non-key attribute | Accepts the item | Rejects an invalid number, duplicate numeric or string set, false NULL marker or malformed binary |
| 5 | UpdateItem with `SET title = pk` and different return modes | Syntax error | Copies the attribute and returns the requested fields |
| 3 | TransactGetItems with a projection and a missing item | HTTP 500 | Returns the projection and an empty entry for the missing item |

Together the suites compare **2,061 HTTP responses per server per build mode**. **2,043** match and **18** have explicit differing expectations. These counts describe the selected fixtures. They do not estimate the probability of compatibility with an arbitrary AWS application.

## SDK and Flocigo routes

The SDK examples in [Python](tests/sdk.py) and [Go](tests/go-sdk/sdk_test.go) use explicit local endpoints, test credentials and the SDKs' own request signing. Use the root or the SDK paths from [the README](README.md#run-locally) when a client expects AWS shapes.

| Behavior | Flocigo-compatible path | SDK path |
| --- | --- | --- |
| DynamoDB transaction reads | `/ddb/` preserves the extra `Responses[].Item.Item` wrapper | `/ddb` returns `Responses[].Item` |
| EventBridge pattern tests | `/eventbridge/` returns `Event` | `/eventbridge` returns `Result` |
| Kinesis records and shards | `/kinesis/` preserves Go's extra base64 layer, iterator field and signed low bits of hash boundaries | `/kinesis` returns normal blob encoding, `NextShardIterator` and full decimal hash boundaries |
| Step Functions | `/sfn/` exposes an object definition, Go execution identifiers and `endDate` | `/sfn` exposes the definition as text, machine-scoped identifiers, `stopDate` and failure details |
| S3 Vectors | `/s3vectors/` supports target names including `CreateVectorIndex` and `SearchVectors` | `/s3vectors` accepts operation paths and SDK names such as `CreateIndex` and `QueryVectors` |
| CloudWatch Logs | `/logs/` preserves regular Floci's `createdTime`, group ARN without `:*`, zero group `storedBytes`, and no stream `arn` or filtered-event `logStreamName` | `/logs` and root requests return AWS/newer-Floci fields, including `creationTime`, `logGroupArn`, stream `arn` and filtered-event `logStreamName` |
| CloudWatch Metrics | Root and `/cloudwatch/` Query responses use regular Floci's namespace-free XML and default `ActionsEnabled=false` | `/cloudwatch` and JSON-target requests use the AWS XML namespace and AWS defaults |

### Additional operations and deliberate differences

- **S3** supports `ListBuckets` at `GET /`. The reference executable returns `NoSuchBucket` there. A boto3 test covers listing the created bucket.
- **DynamoDB** adds `DescribeTable`, `ListTables`, `UpdateTable`, `DeleteTable`, `Scan`, `BatchGetItem`, `BatchWriteItem`, `TagResource`, `UntagResource`, `ListTagsOfResource` and `ExecuteStatement`. The statement parser supports a subset of SELECT, INSERT, UPDATE and DELETE, including typed parameters, key predicates and paging. The [extension tests](tests/extensions.py) show the supported forms.
- **DynamoDB updates** accept `SET title = :t` with a bound `:t` value. The reference rejects this expression. Its separate 14-test smoke run has 13 passes and one narrowly matched expected failure. The Zig smoke test requires success. Numbers used in key ordering and arithmetic retain decimal precision.
- **DynamoDB documents** support nested projection and condition paths, attribute-to-attribute updates and projected transactional reads. For example, projecting `title` in `TransactGetItems` can trigger a Go HTTP 500. Zig returns the projected value. Zig also checks non-key values for malformed numbers, duplicate set members, invalid binary encoding and invalid NULL markers before accepting a write. [Regression tests](tests/regressions.py) cover these cases.
- **SQS** adds JSON protocol support, `GetQueueUrl`, `ListQueues`, `GetQueueAttributes`, `SetQueueAttributes`, `ChangeMessageVisibility`, `PurgeQueue` and `DeleteQueue`. The JSON and Query clients share queues, messages, receipts, delay and visibility state.
- **S3 Vectors** resumes after the last returned key so a page boundary does not omit the first unreturned item. The tests check replacements, distance ties and sorted results.
- **Data handling** uses a Zig snapshot and an offline Go importer. The [migration tests](tests/migration.py) build real Go snapshots, verify data after a Zig restart, reject damaged inputs and check that existing files are preserved. The default storage is durable: with `-data-dir`, DynamoDB, EventBridge and S3 state survive restarts. `-s3-volatile` keeps S3 objects in memory like before. It never opens the Go files for live writes.
- **Lambda** requires explicit opt-in before executing a local bootstrap. Its process environment starts from a limited set of variables and the package configuration. The default echo behavior needs no subprocess.

## Service boundaries

| Service | Scope and limits |
| --- | --- |
| S3 | Bucket and object tags, conditional reads, range requests, metadata, copy, multipart operations, bulk deletion and listings. With `-data-dir` the buckets, uploads, object bodies, metadata and tags persist in `s3-objects/` and the snapshot index; empty bodies are stored inline. Bodies of at least 1 MiB map read-only out of `s3-objects/` and are not charged to the store ceiling; smaller bodies stay in the retained heap (charged) with their durable file. `-s3-volatile` keeps S3 in memory like earlier releases. Versioning stores the setting without keeping old object versions. ACL reads report a fixed owner and full control. Configuration writes listed below are compatibility acknowledgements. |
| SQS | Standard queues, binary and string attributes, delay, long polling and receipt handling. Some administrative attributes are metadata only. FIFO ordering groups, deduplication, automatic expiry and redrive processing are outside this implementation. |
| DynamoDB | Primary and secondary keys, conditions, projections, updates and transactions share an in-memory store. Queries scan and order matching data. Throughput and stream settings are metadata. Capacity metering, a stream consumer API and the entire PartiQL language are outside the implementation. |
| EventBridge | Buses, rules, event matching, JSON path input selection and templates with local SQS delivery. Scheduled rules are interpreted by a Zig scheduler: at most once per minute, when an exclusive request crosses a minute bucket, each enabled rule delivers one Scheduled Event to its SQS targets and records the consumed bucket in the snapshot, so restarts never redeliver. Validation of the expression text stays compatible with Flocigo; an expression the scheduler cannot interpret never fires. Rule targets persist with the rest of the state. The CLI accepts target ARNs. Outbound HTTP dispatch is available to an embedding application through its own client. |
| Kinesis | Record writes and iterator reads with stream and shard metadata. Retention settings do not expire stored records. The resharding endpoints report the reference's informational results without repartitioning stored records. |
| Step Functions | Synchronous interpreter with a 100-step limit. Both paths support Succeed, Fail, Wait and numeric or equality Choice tests. On `/sfn/`, Pass ignores Result and Next as in Go, so a Pass without End exhausts the step limit. On `/sfn`, Pass honors Result and Next, and Choice also supports typed tests. Task, Map and Parallel advance without invoking services or running branches. StopExecution updates a recorded execution. It cannot interrupt a running Wait. There is no Retry or Catch engine. |
| Lambda | Inline ZIP uploads, code download, DryRun, synchronous and Event invocations. Unregistered managed runtimes echo the payload. Local Linux `provided.*` execution requires trusted packages. A callback can provide another runtime. |
| S3 Vectors | Float32 storage, exact cosine or Euclidean search, metadata filters and bounded top-K selection. Search scans stored vectors. Encryption configuration is metadata. |
| CloudWatch Logs | Log groups, streams, events, retention, deletion protection, KMS association metadata and both tag APIs. The SDK path returns AWS-shaped fields; the trailing-slash path preserves regular Floci's older `createdTime`/ARN shape. `FilterLogEvents` supports terms, quoted phrases, `?` alternatives and `-` exclusions on the SDK path, and regular Floci's simple substring match on the trailing-slash path. JSON selector patterns, subscription filters, metric filters, Logs Insights, deliveries and account/cross-account policies are not implemented. Logs are volatile even with `-data-dir`. |
| CloudWatch Metrics | Metric datapoints, statistics, `GetMetricData` metric-stat queries, alarms, alarm state changes and alarm tags over Query XML and Granite JSON. Alarm evaluation, composite alarms, metric math expressions, dashboards, metric streams and anomaly detectors are not implemented. Metrics and alarms are volatile even with `-data-dir`. |

S3 accepts configuration PUT and DELETE requests for `acl`, `cors`, `website`, `policy`, `lifecycle`, `logging`, `replication`, `requestPayment`, `accelerate`, `notification`, `analytics`, `inventory`, `metrics`, `ownershipControls`, `publicAccessBlock`, `intelligent-tiering`, `object-lock` and `encryption`. Their settings have no enforcement or durable effect. The [S3 tests](tests/test_s3.py) check that these requests leave the bucket usable.

SNS remains a library surface. [Dispatcher](src/delivery.zig) supports direct delivery and filtered fan-out to SQS or HTTP, including raw messages or notification envelopes. It also supports EventBridge target selection and delivery. Lambda destinations return `LambdaNotImplemented`. The server exposes no SNS topic lifecycle API.

CloudWatch Logs has no Flocigo counterpart, so it is covered by its own HTTP suite and an optional boto3 round trip rather than the shared differential scenarios. The trailing-slash route is checked against regular Floci's response shape. The service uses the same request arena and retained store as the other handlers. Event keys include the group, stream and monotonically increasing sequence, which keeps `GetLogEvents`, `FilterLogEvents` and paging deterministic without an unbounded in-memory index.

CloudWatch Metrics also has no Flocigo counterpart. The root Query shape was checked against regular Floci, including namespace-free response envelopes and its Query defaults. The JSON path accepts the SDK's Granite target and returns AWS-shaped fields. The service keeps one retained entry per datapoint and deduplicated metric identities under `metrics/index/`, so `ListMetrics` does not scan every datapoint.

The [embedded error catalog](src/errmap.zig) provides 108 canonical codes. Its family mappings cover 56 S3, 31 DynamoDB and 29 SQS cases, including shared codes. Like the reference library, it is independent of the HTTP services' own renderers. The [Go fixture](tests/fixtures/catalog_test.go) renders every code and two unknown codes for all three families twice, with defaults and with overrides. The Zig test checks all 660 statuses, header sets and exact body bytes separately from the HTTP scenarios. The Zig helper rejects invalid UTF-8, unsafe header values and conflicting extra JSON members.

The [SigV4 comparison](tests/signatures.zig) compiles the public Zig package into an independent test. A [Go fixture](tests/fixtures/sigv4/signatures_test.go) uses the reference signing library to sign and verify 128 local requests. The test compares the payload hash or unsigned marker, complete canonical request and Authorization header byte for byte. It verifies each signature in Zig and requires a changed query to fail verification. Cases cover two regions, four header combinations, Unicode paths, repeated query parameters, multiple methods and both signed and unsigned payloads. This exercise uses disposable fixture credentials without network access.

## Verification

The [test runner](tests/check.py) combines the following checks for each Zig build. The counts below apply to each Linux build with all optional suites enabled. The HTTP response counts above are included in the two comparison groups.

| Group | Tests |
| --- | ---: |
| Zig unit and ownership checks | 55 |
| Cross-library signature test with 128 fixtures | 1 |
| Shared scenarios against Zig and Go | 56 |
| Paired edge cases, one group per service | 8 |
| Snapshot conversion | 4 |
| HTTP smoke | 14 |
| Input and storage safety | 6 |
| Correctness regressions | 17 |
| Transport and listener options | 10 |
| Scheduled EventBridge delivery | 3 |
| Generated inputs, storage and concurrency | 7 |
| Additional DynamoDB and SQS operations | 10 |
| CloudWatch Logs | 5 |
| CloudWatch Metrics | 4 |
| Configurable limits and disk storage | 3 |
| boto3 | 18 |
| AWS SDK for Go v2 | 8 |
| **Total per mode** | **226** |

Unit tests run with Zig's leak-checking allocator, inject allocation failures into store mutations and exercise cross-request data lifetimes. Eight [allocation failure tests](src/allocation_test.zig) fail each allocation in turn during a representative request to each service and check that the original state remains readable afterwards. Integration tests check rollback on snapshot failure, simultaneous transaction readers, overwrites during response transmission, hostile ZIP paths, runtime timeouts, oversized bodies and malformed requests. These checks sample many inputs. They cannot establish equivalence for every request, timing or failure mode.

See the [memory checks](MEMORY.md), [how to run the tests](README.md#verify) and [the performance report](BENCHMARKS.md).
