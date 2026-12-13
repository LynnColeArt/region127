# Memory and concurrency checks

On December 13, 2026, the ReleaseSafe server finished 1,130,496 verified requests in one process with **5.40 MiB resident**. Every sample after a batch was between 5.34 and 5.55 MiB. These measurements describe a bounded, changing workload on Linux x86-64. Applications that keep adding data can use more memory.

## What changed

The first stress run ended at 20.89 MiB even though the workload repeatedly replaced and deleted the same resources. I reproduced growth with concurrent S3 clients alternating object sizes over persistent connections. A diagnostic build retained 13 entries and 2,436 bytes of store data between batches, with the map capacity unchanged. The process kept more memory mapped. With fixed-size writes in isolation the same growth did not appear.

Flocizig now uses [a checked allocator per emulator](src/root.zig) for the map and its retained keys, bodies, metadata and typed vector coordinates. All workers allocate and free stored data through that one allocator under the exclusive store lock. The per-emulator allocator stays at a stable address until the last stored entry is released. This replaces the global multi-threaded allocator for retained state. Brief scratch allocations and job storage have separate lifetimes. The ReleaseSafe executable grew by 4,736 bytes.

[The stress client](tests/soak.py) starts a fresh server and uses eight workers. A batch opens new connections and runs 128 cycles per worker. Each cycle uses 23 requests across S3, DynamoDB, SQS, S3 Vectors, Kinesis, EventBridge, Lambda and Step Functions. The client checks the returned object bytes, documents, receipts, vector coordinates, records, rules, invocation results and completed execution output. Blob sizes rotate through 1, 16, 64 and 256 KiB. Each worker reuses resource names. The measurements exclude setup requests.

| ReleaseSafe server | Batches | Verified requests | Object bytes written | After setup | After first batch | After last batch | Peak |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| [Original allocator](tests/soak-before-allocator.csv) | 16 | 376,832 | 1,413,480,448 | 2,860 | 5,888 | 21,388 | 22,840 |
| [Per-emulator allocator](tests/soak-results.csv) | 16 | 376,832 | 1,413,480,448 | 2,840 | 5,620 | 5,628 | 8,004 |
| [Extended run](tests/soak-extended.csv) | 48 | 1,130,496 | 4,240,441,344 | 2,844 | 5,628 | 5,528 | 7,960 |

The four memory columns are in KiB, sampled from `VmRSS` and `VmHWM` in `/proc/PID/status`. Each row was a separate run. The samples include stacks, mapped code and allocator overhead. A stable RSS for these runs alone cannot establish freedom from leaks. The [original benchmark](bench/BEFORE.md) identifies the earlier build. The [main report](BENCHMARKS.md) uses the per-emulator allocator.

## Ownership and failure tests

- Debug and ReleaseSafe each passed 43 Zig tests with the Go error fixtures supplied. Normal tests use `std.testing.allocator` for leak checks. An [allocation test](src/allocation_test.zig) compares requested bytes, retained bytes and entry count before and after every delete while rotating the blob sizes above.
- Two concurrent writers replace an S3 object while a reader checks that the body, MD5 ETag, MIME type and metadata belong to the same version. A held response is checked again after destroying the store. Other tests release the request arena before reading stored values, or delete a Lambda function before its asynchronous invocation has finished.
- [Journal tests](src/core.zig) exercise rollback and release at each allocation failure. [Eight failure-injection tests](src/allocation_test.zig) cover one mutating request per service. Failed requests must preserve the prior data. [Integration tests](tests/robustness.py) include concurrent transaction readers, response transmission during overwrite and malformed inputs.
- Valgrind Memcheck 3.22.0 ran all 43 tests with zero reported errors and zero suppressed errors. It observed 1,267 allocations, 1,267 frees and zero live bytes at exit. The instrumented tests link libc to expose store backing allocations and repeat the store failure-injection trial directly on the C allocator. Valgrind's malloc totals cover intercepted allocations. They exclude allocations served entirely inside Zig arenas or direct memory mappings.
- ThreadSanitizer ran all 43 tests and an instrumented HTTP server with eight workers, three batches and eight cycles per worker. It reported no races in those tests. The HTTP exercise checked 4,416 requests. Sanitizer builds are separate from the shipped executable and all performance measurements.

An early Valgrind run could not translate a host SHA instruction. The reproducible Memcheck configuration uses the LLVM backend and x86-64-v2 on this host. A subsequent preliminary run reported a late `futex` wake on the waiting thread's stack inside Zig 0.16.0's `Io.Threaded.Future.start` during a loopback test. In the installed standard library, the worker increments the completion flag before issuing the wake and the wake path explicitly handles an invalidated address. With Valgrind's fair scheduler the check completed without the warning. There is no project suppression file. Different scheduling may expose a warning again.

## Reproduce

For ordinary tests and resource limits, see [the README](README.md#memory-and-failure-handling). For the longer checks, run the following commands at the project root on Linux. The two CSV files are diagnostics. There is no machine-specific pass threshold for resident memory.

```sh
zig build -Doptimize=ReleaseSafe
python3 tests/soak.py > /tmp/flocizig-soak.csv
python3 tests/soak.py --batches 48 > /tmp/flocizig-long.csv
python3 tests/memcheck.py --go ../flocigo --tool both
```

[The instrumentation runner](tests/memcheck.py) accepts `--tool memcheck` or `--tool tsan` to run just one tool. Memcheck needs Valgrind on `PATH`. The ThreadSanitizer build uses Zig's LLVM backend and libc. Omitting `--go` skips one test that compares the generated Go error fixtures. No external cloud credentials or network service are needed.

These checks reduce risk and cover the exercised executions. Zig permits manual lifetime management, and safety checks cannot prove the absence of races or invalid memory access. The Linux Lambda bootstrap runtime remains an explicit opt-in for trusted code and runs with the host user's permissions.
