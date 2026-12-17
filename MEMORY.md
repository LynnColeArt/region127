# Memory and concurrency checks

On December 13, 2026, before the rename to Region 127, the ReleaseSafe server finished 1,130,496 verified requests in one process with **5.40 MiB resident**. Every sample after a batch was between 5.34 and 5.55 MiB. These measurements describe a bounded, changing workload on Linux x86-64. Applications that keep adding data can use more memory.

## What changed

The first stress run ended at 20.89 MiB even though the workload repeatedly replaced and deleted the same resources. I reproduced growth with concurrent S3 clients alternating object sizes over persistent connections. A diagnostic build retained 13 entries and 2,436 bytes of store data between batches, with the map capacity unchanged. The process kept more memory mapped. With fixed-size writes in isolation the same growth did not appear.

Region 127 now uses [a checked allocator per emulator](src/root.zig) for the map and its retained keys, bodies, metadata and typed vector coordinates. All workers allocate and free stored data through that one allocator under the exclusive store lock. The per-emulator allocator stays at a stable address until the last stored entry is released. This replaces the global multi-threaded allocator for retained state. Brief scratch allocations and job storage have separate lifetimes. The ReleaseSafe executable grew by 4,736 bytes.

[The stress client](tests/soak.py) starts a fresh server and uses eight workers. A batch opens new connections and runs 128 cycles per worker. Each cycle uses 23 requests across S3, DynamoDB, SQS, S3 Vectors, Kinesis, EventBridge, Lambda and Step Functions. The client checks the returned object bytes, documents, receipts, vector coordinates, records, rules, invocation results and completed execution output. Blob sizes rotate through 1, 16, 64 and 256 KiB. Each worker reuses resource names. The measurements exclude setup requests.

## Configurable ceilings and disk-backed values

The retained-store ceiling and entry ceiling are now configuration, not constants. `-store-limit-mb 0` and `-max-entries 0` remove them for a workload that needs more than the defaults, and `-max-body-mb` and `-multipart-limit-mb` control the request-side buffers. The defaults remain 512 MiB, 100,000 entries, 16 MiB and 64 MiB.

These paragraphs describe the build current at their writing. Since the rename, S3 bodies are durable: with `-data-dir`, every S3 body is written to `s3-objects/`; bodies of at least 1 MiB map read-only and stream from the file, leaving the retained heap, while smaller bodies stay in the retained heap (charged to the ceiling) with their durable file. The retained ceiling again bounds small-object workloads. `-s3-volatile` returns to the behavior the stress tables above measured. `-disk-storage` additionally writes the other services' large retained values into `.s3-blobs` and maps them read-only. Mapped bytes are not charged to the store ceiling; the store deletes a blob when its entry is replaced or removed, and clears stale files when a new server starts.

An interim build mapped every durable body. Under the standard soak its resident set grew about 12 MiB over 16 batches with 1 to 256 KiB bodies, and per-page allocation-failure injection missed it: the mapped churn, not a lost reference, held the pages. The leak checker caught the real regression, a leaked hex-buffer intermediate in the object index key on every object delete. Both are fixed; the durable soak below is stationary.

| ReleaseSafe server | Batches | Verified requests | Object bytes written | After setup | After first batch | After last batch | Peak |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| [Original allocator](tests/soak-before-allocator.csv) | 16 | 376,832 | 1,413,480,448 | 2,860 | 5,888 | 21,388 | 22,840 |
| [Per-emulator allocator](tests/soak-results.csv) | 16 | 376,832 | 1,413,480,448 | 2,840 | 5,620 | 5,628 | 8,004 |
| [Extended run](tests/soak-extended.csv) | 48 | 1,130,496 | 4,240,441,344 | 2,844 | 5,628 | 5,528 | 7,960 |
| [Region 127](tests/soak-region127.csv) | 16 | 376,832 | 1,413,480,448 | 2,840 | 5,620 | 5,640 | 7,688 |
| [Region 127 durable](tests/soak-durable.csv) | 16 | 376,832 | 1,413,480,448 | 3,504 | 7,068 | 7,096 | 9,072 |

On December 14, we repeated the 16-batch test with [Region 127 at `66e206d`](BENCHMARKS.md#region-127-build-check). A termination signal interrupted the first attempt after batch 14. The last row reports a fresh, uninterrupted run. We also repeated both Memcheck runs and the ThreadSanitizer checks below on this revision.

The four memory columns are in KiB, sampled from `VmRSS` and `VmHWM` in `/proc/PID/status`. Each row was a separate run. The samples include stacks, mapped code and allocator overhead. A stable RSS for these runs alone cannot establish freedom from leaks. The [original benchmark](bench/BEFORE.md) identifies the earlier build. The [main report](BENCHMARKS.md) uses the per-emulator allocator.

## Ownership and failure tests

- Debug and ReleaseSafe each passed 46 Zig tests with the Go error fixtures supplied. Normal tests use `std.testing.allocator` for leak checks. An [allocation test](src/allocation_test.zig) compares requested bytes, retained bytes and entry count before and after every delete while rotating the blob sizes above.
- Two concurrent writers replace an S3 object while a reader checks that the body, MD5 ETag, MIME type and metadata belong to the same version. A held response is checked again after destroying the store. Other tests release the request arena before reading stored values, or delete a Lambda function before its asynchronous invocation has finished.
- [Journal tests](src/core.zig) exercise rollback and release at each allocation failure. [Eight failure-injection tests](src/allocation_test.zig) cover one mutating request per service. Failed requests must preserve the prior data. [Integration tests](tests/robustness.py) include concurrent transaction readers, response transmission during overwrite and malformed inputs.
- Valgrind Memcheck 3.22.0 ran all 46 tests with its default scheduler, then repeated them with fair scheduling. Each pass reported zero errors, zero suppressions, 1,264 intercepted allocations, 1,264 frees and zero live bytes at exit. The instrumented tests link libc to expose store backing allocations and repeat the store failure-injection trial directly on the C allocator. Valgrind's malloc totals cover intercepted allocations. They exclude allocations served entirely inside Zig arenas or direct memory mappings.
- ThreadSanitizer ran all 46 tests and an instrumented HTTP server with eight workers, three batches and eight cycles per worker. It reported no races in those tests. The HTTP exercise checked 4,416 requests. Sanitizer builds are separate from the shipped executable and all performance measurements.

### Isolating the loopback warning

An early Valgrind run could not translate a host SHA instruction. The Memcheck configuration uses the LLVM backend and x86-64-v2 on this host. A later run reported a late `futex` wake on a waiting thread's stack in Zig 0.16.0's `Io.Threaded.Future.start`. The warning appeared in three consecutive default-scheduler runs during the loopback delivery test, even though fair scheduling had completed cleanly. Explicitly joining the receiver thread alone did not clear the warning.

A [standalone diagnostic](tools/host_connect.zig) reproduced the same warning using only Zig's standard library. It opens 20 loopback connections using `Io.net.HostName.connect`, the operation used by `std.http.Client`. A paired trial uses an inline resolver for that single numeric address. We ran the checked-in diagnostic nine times per configuration. Memcheck reported the wake in eight of nine threaded runs and none of the inline runs. One threaded run also reported 288 bytes of pthread thread-local storage as possibly lost at exit. There were no definitely lost bytes in that diagnostic.

In the installed standard library, the worker increments the completion flag before issuing the wake. The Linux wake path handles an invalidated address. The [delivery test](src/delivery.zig) now uses inline resolution for its one loopback address and joins the separate receiver thread. It still sends all three real HTTP requests. The [concurrent writer test](src/allocation_test.zig) also explicitly joins both workers before reading their results. These test changes leave the measured server executable unchanged. The runner checks both scheduling modes without project suppressions.

The CLI does not perform outbound HTTP delivery. An embedding application supplies its own HTTP client. The standard-library warning may still appear with a caller's threaded resolver. The installed Zig standard library was left unchanged.

## Reproduce

For ordinary tests and resource limits, see [the README](README.md#memory-and-failure-handling). For the longer checks, run the following commands at the project root on Linux. The two CSV files are diagnostics. There is no machine-specific pass threshold for resident memory.

```sh
zig build -Doptimize=ReleaseSafe
python3 tests/soak.py > /tmp/region127-soak.csv
python3 tests/soak.py --runtime-flags "-data-dir /tmp/region127-durable" > /tmp/region127-durable.csv
python3 tests/soak.py --batches 48 > /tmp/region127-long.csv
python3 tests/memcheck.py --go ../flocigo --tool both
```

[The instrumentation runner](tests/memcheck.py) accepts `--tool memcheck` or `--tool tsan` to run just one tool. Memcheck needs Valgrind on `PATH`; the durable soak also passes under `--tool tsan`. The ThreadSanitizer build uses Zig's LLVM backend and libc. Omitting `--go` skips one test that compares the generated Go error fixtures. No external cloud credentials or network service are needed.

To investigate the standard-library warning separately on Linux x86-64, run each resolver in a separate test process. The threaded case may trigger Memcheck's exit code 97. Results depend on scheduling.

```sh
folder=$(mktemp -d)
for resolver in default inline; do
    zig test tools/host_connect.zig -ODebug -fllvm -lc -fvalgrind -mcpu=x86_64_v2 \
        --test-no-exec --test-filter "$resolver" -femit-bin="$folder/$resolver"
    valgrind --tool=memcheck --leak-check=full --error-exitcode=97 --track-origins=yes "$folder/$resolver"
done
```

These checks reduce risk and cover the exercised executions. Zig permits manual lifetime management, and safety checks cannot prove the absence of races or invalid memory access. The Linux Lambda bootstrap runtime remains an explicit opt-in for trusted code and runs with the host user's permissions.
