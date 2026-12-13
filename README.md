# Flocizig

Flocizig is a loopback AWS emulator written in Zig 0.16.0. It implements a subset of the eight HTTP services mounted by [Flocigo](https://github.com/LynnColeArt/flocigo) at `2eb62ee`. It builds with the Zig standard library alone. The [benchmark report](BENCHMARKS.md) compares it to Flocigo and Floci 1.5.18.

## Quick start

```sh
zig build -Doptimize=ReleaseSafe
./zig-out/bin/flocizig -addr 127.0.0.1:9000
```

The address above is the default. From another terminal, try an S3 round trip.

```sh
curl -fsS -X PUT http://127.0.0.1:9000/books
curl -fsS -X PUT --data-binary 'Treasure Island' http://127.0.0.1:9000/books/title
curl -fsS http://127.0.0.1:9000/books/title
```

For DynamoDB and EventBridge persistence, supply `-data-dir /path/to/private/directory`. Use one server per directory. The server atomically replaces `flocizig-v1.json` on changes. Use a fresh directory since the snapshot format differs from Go's. Other services are volatile. A snapshot write error returns HTTP 500 and leaves the change in memory. Snapshot size must stay below 128 MiB.

## Compatibility

Use path-style requests as in [the shared HTTP tests](tests/http_test.py). JSON services dispatch on the operation suffix of `X-Amz-Target`. Region and account defaults are `us-east-1` and `123456789012`.

| Route | Implemented behavior | Limits |
|---|---|---|
| `/` | S3 bucket and object lifecycle, prefix listing, HEAD, single byte ranges, ETags, If-None-Match, copying, tags, multipart initiate/upload/list/complete/abort | Basic XML handling. No full ACL, versioning, list pagination, bulk deletion or signature validation. |
| `/2015-03-31/functions` | Lambda create, list, get, code download, delete and `floci/echo` invocation including Event and DryRun responses | Checks ZIP signatures. Does not unpack or run uploaded programs. |
| `/sqs/` | Query/XML queue creation, URL lookup, send, receive, visibility timeout, delete message, visible count | One message per receive, no long polling, delay or FIFO deduplication. |
| `/ddb/` | CreateTable, PutItem, GetItem, DeleteItem, simple SET and REMOVE updates, hash and optional range keys | No condition evaluation, transactions, secondary indexes or full attribute validation. Unsupported write conditions are rejected. |
| `/eventbridge/` | Create, list, describe and delete buses. Put, list, describe, enable, disable and delete rules. | No target execution or event delivery. |
| `/kinesis/` | Stream lifecycle, shard listing, put one or many records, iterators, reads and retention settings | Follows Go's extra base64 encoding on read. Reshard operations are informational, retention does not expire records. |
| `/sfn/` | Machine lifecycle, synchronous start, describe and list executions. Pass, Succeed, Fail and basic equality Choice states. | Task, Map and Parallel advance without dispatch. No Wait, asynchronous cancellation or full ASL. |
| `/s3vectors/` | Vector bucket and index lifecycle, put, get, list, delete, top-K cosine and Euclidean search | Exact scan with f64 arithmetic. No filters, pagination or complete response projections. |

This is a local development server for trusted clients. It has no authentication or TLS. SDK compatibility depends on the route and operation. Error shapes, validation and metadata differ from Go and AWS. The Go library-only services and embedded library API are outside this executable.

## Memory and concurrency

Use ReleaseSafe for optimized builds with safety checks. Debug and ReleaseSafe retain Zig's bounds and overflow checks. The store owns copies of keys, values and MIME types. A mutex protects operations on the shared map. Handlers copy or serialize results into a request arena before releasing the lock. The HTTP writer finishes before the arena resets. Unit tests use Zig's leak-detecting allocator.

The server limits active connections to 64, request bodies to 16 MiB, multipart assembly to 64 MiB, JSON nesting to 64 levels, and stored keys plus values and MIME types to 512 MiB or 100,000 entries. These limits exclude allocator overhead and temporary data. Large listings and searches can require significant additional memory. Idle connections occupy slots and there is no request timeout. Runtime checks and tests cannot guarantee memory safety.

## Verification

Run from the repository root with Zig and Python 3.

```sh
zig build test
zig build -Doptimize=ReleaseSafe
python3 tests/http_test.py -v
python3 tests/safety.py -v
```

To exercise the same HTTP tests against an existing Go build, use `SERVER=/absolute/path/to/flocigo python3 tests/http_test.py -v`. At Go revision `2eb62ee`, the standard `SET title = :t` expression with a `:t` value binding produced a ValidationException. The test remains enabled to track that difference.
