# Region 127 👽

*We have AWS at home.*

Your nearest AWS region is `127.0.0.1`. Region 127 runs as a local HTTP server or an embedded Zig library. It ports the eight HTTP services in [Flocigo](https://github.com/LynnColeArt/flocigo) to Zig 0.16.0 and adds CloudWatch Logs and Metrics services modeled on [Floci](https://github.com/floci-io/floci). The server builds from the Zig standard library alone. The standard checks run on Linux and macOS. The reference comparisons use Linux x86-64.

See [functional coverage](PARITY.md) for the operation list and deliberate differences. The [benchmark report](BENCHMARKS.md) and [offline explorer](bench/explorer.html) compare Zig, Go, the JVM and native Java. The [memory results](MEMORY.md) cover storage reuse, lifetime tests and external instrumentation.

## Install

Packages include the `region127` server and the `region127-import-go` snapshot importer. Start the server explicitly with `region127 serve`. Installation does not start a background service.

### Homebrew

The [Lynn Cole Art tap](https://github.com/LynnColeArt/homebrew-tools) compiles the versioned source archive locally with Zig 0.16.0.

```sh
brew install --build-from-source lynncoleart/tools/region127
brew test lynncoleart/tools/region127
```

### Debian and Ubuntu

The [Kinetic Actor archive](https://packages.kinetic.actor/) provides AMD64 and ARM64 packages. If you already use this archive, skip to `sudo apt update`. Otherwise, add it once using the following commands with curl and CA certificates installed.

```sh
(
  set -eu
  key=$(mktemp)
  trap 'rm -f "$key"' EXIT
  curl -fsSL https://packages.kinetic.actor/kinetic-actor-archive-keyring.gpg -o "$key"
  echo "6976f3b4f5f690c2212e2cf96c4f42fb5a684290e9b8013513195d2fcec0a0fd  $key" | sha256sum -c -
  sudo install -d -m 0755 /etc/apt/keyrings
  sudo install -m 0644 "$key" /etc/apt/keyrings/kinetic-actor.gpg
  echo 'deb [signed-by=/etc/apt/keyrings/kinetic-actor.gpg] https://packages.kinetic.actor/ ./' \
    | sudo tee /etc/apt/sources.list.d/kinetic-actor.list
)
sudo apt update
sudo apt install region127
```

### GitHub releases

Download the [latest release](https://github.com/LynnColeArt/region127/releases/latest) for Linux or macOS and the matching `SHA256SUMS`. Select `amd64` for x86-64 or `arm64` for Apple silicon and other ARM64 systems. Compare the archive’s `shasum -a 256` output with its line in `SHA256SUMS` before extracting. Run `./region127 serve` from the extracted directory. The macOS archives are not notarized. Homebrew builds locally.

## Run locally

For a source checkout, use Zig 0.16.0 to build both commands.

```sh
zig build install migration-tool -Doptimize=ReleaseSafe
./zig-out/bin/region127 serve
```

The server listens on `127.0.0.1:9000` by default. Pass `-addr 127.0.0.1:0` to pick a free port and print the address. Existing scripts can omit `serve`. Try these requests in a second terminal with a fresh server on the default port.

```sh
url=http://127.0.0.1:9000
curl -fsS -X PUT "$url/books"
curl -fsS -X PUT --data-binary 'Treasure Island' "$url/books/title"
curl -fsS "$url/books/title"
```

The last request returns `Treasure Island`. Use `--help` to list the switches.

| Service | Server path | boto3 endpoint suffix | Wire format |
| --- | --- | --- | --- |
| S3 | `/` | root | Path-style REST and XML |
| Lambda | `/2015-03-31/functions` | root | REST, JSON and bytes |
| SQS | `/sqs/` | `/sqs` | Query and XML, AWS JSON |
| DynamoDB | `/ddb/` | `/ddb` | AWS JSON |
| EventBridge | `/eventbridge/` | `/eventbridge` | AWS JSON |
| Kinesis | `/kinesis/` | `/kinesis` | AWS JSON |
| Step Functions | `/sfn/` | `/sfn` | AWS JSON |
| S3 Vectors | `/s3vectors/` | `/s3vectors` | AWS JSON and operation paths |
| CloudWatch Logs | `/logs/` (regular Floci shape) | `/logs` | AWS JSON 1.1 (`Logs_20140328.*`) |
| CloudWatch Metrics | `/cloudwatch/` and root Query | `/cloudwatch` | Query XML and AWS JSON 1.1 (`GraniteServiceVersion20100801.*`) |

For SDK clients, use the suffixes shown without a trailing slash. AWS JSON requests can also use the root when they carry a recognized `X-Amz-Target`. Flocigo's trailing-slash paths preserve a few unusual Go response shapes. The same convention applies to CloudWatch Logs: `/logs` and root requests return AWS/newer-Floci fields, while `/logs/` preserves regular Floci's `createdTime`, group ARN without `:*`, zero group `storedBytes`, and omitted stream `arn` and filtered-event `logStreamName`. [The compatibility notes](PARITY.md#sdk-and-flocigo-routes) explain those differences.

A boto3 example with local credentials and an explicit loopback endpoint follows.

```python
import boto3
from botocore.config import Config

s3 = boto3.client(
    "s3",
    endpoint_url="http://127.0.0.1:9000",
    region_name="us-east-1",
    aws_access_key_id="test",
    aws_secret_access_key="test",
    config=Config(proxies={}, s3={"addressing_style": "path"}),
)
s3.create_bucket(Bucket="library")
s3.put_object(Bucket="library", Key="sample", Body=b"hello")
assert s3.get_object(Bucket="library", Key="sample")["Body"].read() == b"hello"
```

CloudWatch Logs uses the same endpoint and the SDK's Logs JSON target. The server supports group and stream lifecycle, `PutLogEvents`, `GetLogEvents`, `FilterLogEvents`, retention policies, deletion protection, KMS association metadata and both tag APIs. The SDK path returns AWS/newer-Floci fields; `/logs/` preserves regular Floci's older shape. Filter patterns on the SDK path support terms, quoted phrases, `?` alternatives and `-` exclusions; the trailing-slash path uses regular Floci's simple substring match. JSON selector patterns are not implemented.

```python
logs = boto3.client(
    "logs",
    endpoint_url="http://127.0.0.1:9000",
    region_name="us-east-1",
    aws_access_key_id="test",
    aws_secret_access_key="test",
)
logs.create_log_group(logGroupName="app")
logs.create_log_stream(logGroupName="app", logStreamName="main")
logs.put_log_events(logGroupName="app", logStreamName="main", logEvents=[
    {"timestamp": 1, "message": "started"},
])
page = logs.get_log_events(logGroupName="app", logStreamName="main", startFromHead=True)
assert [event["message"] for event in page["events"]] == ["started"]
```

CloudWatch Metrics accepts regular Floci's Query protocol at the root or `/cloudwatch/`, and the SDK JSON protocol with `X-Amz-Target: GraniteServiceVersion20100801.*`. It supports `PutMetricData`, `ListMetrics`, `GetMetricStatistics`, `GetMetricData`, `PutMetricAlarm`, `DescribeAlarms`, `DeleteAlarms`, `SetAlarmState` and the three tag operations. Alarms are stored and can be read back or moved with `SetAlarmState`; there is no background alarm evaluator. Metrics and alarms are volatile like CloudWatch Logs.

### Local trust and configuration

Use this HTTP server with trusted local clients. It accepts unsigned requests by default. It has no TLS or IAM policy engine.

- `-verify-signatures` checks fixture signatures, including S3 presigned GET and PUT URLs. The default fixture is `test` / `test`. Override both `REGION127_ACCESS_KEY_ID` and `REGION127_SECRET_ACCESS_KEY` together. Use disposable test values. The server never needs your AWS account credentials.
- `FLOCI_REGION`, then `AWS_REGION`, sets S3 bucket location and the region header. SQS queue ARNs use `AWS_REGION`, then `AWS_DEFAULT_REGION`. Both default to `us-east-1`. Other service identities follow Flocigo's local fixtures.
- `-io-timeout-ms` defaults to 15000 and accepts 100 through 300000. This deadline covers reading a request and writing a response. It is suspended during handler work such as SQS long polling.
- `floci/echo` works in process. **Enable `-allow-local-runtimes` only with trusted clients and packages.** On Linux this lets uploaded `provided.*` Lambda bootstrap programs run as your user with direct host access. Archive validation, a fresh working directory and a limited environment provide no sandbox. The default rejects host execution.
- `-store-limit-mb` sets the retained-store ceiling (default 512). `-max-entries` sets the entry ceiling (default 100000). Pass `0` for either switch to remove that ceiling.
- `-max-body-mb` and `-multipart-limit-mb` set the request-body and assembled-multipart ceilings (defaults 16 and 64).
- `-disk-storage` requires `-data-dir`. It keeps large retained values in `.s3-blobs` under the data directory and maps them read-only. S3 bodies already live in `s3-objects/`, stream from the file on `GET` and are not charged to the retained ceiling. Without these switches, all values stay in the retained heap and count against the store ceiling.

### Save state or import from Go

Supply `-data-dir /path/to/private/directory` to save DynamoDB tables, items, indexes and tags, EventBridge buses, rules, rule targets and schedule state, and S3: buckets, objects, uploads, metadata and tags. S3 bodies are written to `s3-objects/` inside the same directory, indexed by `region127-v1.json`, and read back on start. Empty objects are stored inline. Bodies of at least 1 MiB map read-only and leave the retained-store ceiling; smaller bodies stay in the retained heap (and count against it) with their durable file. This is the default; pass `-s3-volatile` to keep S3 in memory like earlier releases. Use a separate directory per running instance. The server atomically replaces `region127-v1.json` after a persistent change. A failed snapshot rolls back the in-memory change and returns HTTP 500. CloudWatch Logs and CloudWatch Metrics are in memory. Without `-data-dir`, all data is in memory.

Stop writes on the Go side or use a consistent copy of its data directory. Run the offline importer before starting Zig on the new directory.

```sh
zig build migrate -- /path/to/flocigo-data /path/to/new-zig-data
./zig-out/bin/region127 serve -data-dir /path/to/new-zig-data
```

The importer reads Flocigo v1 `ddb/store.json` and `eventbridge/store.json`. It can import either file alone. It leaves the sources untouched and refuses to replace an existing Zig snapshot. `zig build migration-tool -Doptimize=ReleaseSafe` installs `zig-out/bin/region127-import-go` as a separate executable. It takes the same two arguments.

### Upgrading from Flocizig

Rebuild and change the command, Zig dependency and import to `region127`. Existing data directories keep using `flocizig-v1.json` in place. To adopt the new filename, stop the server and rename that file to `region127-v1.json` only if the destination is absent. If both files exist, the server and importer report `AmbiguousSnapshots` and leave both untouched.

For signed requests, the old `FLOCIZIG_` credential pair still works when neither `REGION127_` variable is set. Set both new variables together. The server rejects incomplete pairs and empty values.

## Embed in a Zig test

Run `zig build example` to exercise [the in-process S3 example](examples/embedded.zig). The package exports the `region127` module and [its public types](src/root.zig). Create one `Emulator`, keep it at a stable address and give each `request` its own arena. Pass the decoded path without a leading slash and a separate query string. Consume the response before releasing the input and resetting the arena. Call `deinit` after outstanding requests finish.

For a sibling project, add the following entry inside `.dependencies` in your `build.zig.zon`.

```zig
.region127 = .{ .path = "../region127" },
```

In `build.zig`, use the same target and optimization mode as the consuming module. Here `root` is that module.

```zig
const dep = b.dependency("region127", .{ .target = target, .optimize = optimize });
root.addImport("region127", dep.module("region127"));
```

The public `Options` type also exposes the retained-store, body and multipart ceilings. Set `disk_storage` with `data_dir` to keep large retained values in files; S3 reads then stream from the mapped file.

Use `registerRunner` for a thread-safe in-process Lambda callback and `waitForIdle` after submitting asynchronous events. Callbacks own their deadlines and return static or job-arena data.

The [delivery module](src/delivery.zig) supports SNS subscriptions and EventBridge dispatch with an explicitly supplied queue emulator or HTTP client. The [loopback test](src/delivery.zig) resolves a single numeric address inline. See the [Zig 0.16 resolver caveat](MEMORY.md#isolating-the-loopback-warning) if you use a threaded HTTP client.

The [signing module](src/signing.zig) exposes canonicalization, SigV4 signing and fixture verification. Use [errmap](src/errmap.zig) to look up protocol-specific statuses or render S3, DynamoDB and SQS errors in a request arena.

## Memory and failure handling

Use Debug for development and ReleaseSafe for optimized execution. Both retain Zig's bounds and arithmetic checks. Each emulator has a dedicated checked allocator for retained data, including vector coordinates. Read operations can share a lock. Writers journal changes and roll back unsuccessful requests. Handlers serialize or copy response data before unlocking. A request arena stays alive through the response write. Asynchronous jobs own copies of their inputs.

| Resource | Limit |
| --- | --- |
| Active connections | 64 |
| HTTP headers and body | 16 KiB headers and `-max-body-mb` (default 16 MiB) |
| HTTP request arena backing | 256 MiB or the larger of the configured body and multipart limits plus 64 MiB per connection, with at most 256 KiB retained for reuse |
| JSON | 64 nesting levels and 262,144 structural markers per parsed document |
| Retained store | 100,000 internal entries and 512 MiB of key, value, MIME and coordinate bytes, or the ceilings from `-max-entries` and `-store-limit-mb` |
| Snapshot | Under 128 MiB |
| Multipart object assembly | 64 MiB, or `-multipart-limit-mb` |
| Lambda | 8 simultaneous local jobs, 6 MiB invocation input, 64 MiB expanded ZIP and 4,096 entries |

These are individual limits. Indexes, allocator overhead, worker stacks, snapshots, additional scratch memory and subprocesses also consume memory. The server has no process-wide RSS cap. `-store-limit-mb 0` and `-max-entries 0` remove the retained-store ceilings for workloads that need them. `-disk-storage` moves large values out of the retained heap; S3 bodies are also streamed from disk on `GET`. Runtime checks, leak detection and allocation-failure tests reduce risk but cannot prove memory safety.

## Verify

Run the standard checks from the project root with Zig and Python 3.

```sh
zig build test
python3 tests/check.py --mode both
```

On Linux, seven tests generate small Lambda packages and exercise `provided.*` bootstraps in temporary directories. On macOS and other non-Linux hosts, the suite skips those tests. Lambda API, echo, archive validation and access checks still run.

To run both AWS SDK suites, add Go 1.26.4 and Python with boto3. These checks run entirely against Region 127 on loopback. The Go SDK dependencies are pinned in [a test-only module](tests/go-sdk/go.mod).

```sh
python3 -m venv /tmp/region127-sdk
/tmp/region127-sdk/bin/python -m pip install boto3==1.44.23
/tmp/region127-sdk/bin/python tests/check.py --mode both --sdk --go-sdk
```

### Compare with Flocigo

The [full comparison](PARITY.md) used local Flocigo revision `2eb62ee`. It adds DynamoDB snapshot persistence and EventBridge fixes to [the public revision `08020a9`](https://github.com/LynnColeArt/flocigo/tree/08020a915673d34e0450c30f992b0ca36d294f0e). The public revision alone cannot produce the DynamoDB snapshots required by the migration tests. If you have the reference checkout, Git and tar, add `--go ../flocigo` to the command above.

The three optional switches work independently. `--go` builds the committed Go revision in a temporary directory, runs its tests, checks both servers against the [same fixtures](tests/parity.py) and verifies migration. A [second suite](tests/edge_cases.py) compares individual requests and requires specific answers from each build for known differences. The runner also generates Go fixtures for the embedded error catalog and a separate SigV4 library test. Both checks need the Go checkout. The SDK tests use local fixture credentials. See [testing results and boundaries](PARITY.md) before relying on a particular service.

For performance measurements, follow [the reproduction instructions](BENCHMARKS.md#reproduce). The benchmark builds committed copies of all three projects and checks each measured workload.

See [upstream attribution](NOTICE.md) for the Flocigo and Floci credits.

## Rebuild the release assets

On Linux with Zig 0.16.0, Python 3, Git, GNU tar, gzip, file and dpkg-deb, check out the release tag and run `python3 tools/release.py /tmp/region127-dist` with a new output directory. The [builder](tools/release.py) uses committed files at HEAD and the commit timestamp. It produces source, four ReleaseSafe archives, both Debian packages and `SHA256SUMS`. Run `sha256sum -c SHA256SUMS` inside the output directory. The builder does not publish or sign anything.
