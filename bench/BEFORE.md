# Four-way baseline before the storage allocator change

On December 13, 2026, we ran the eight-round [four-way benchmark](../BENCHMARKS.md) with Flocizig `ed8dc696278fad9a97e2c42cc58725ec748ed8b3`, Flocigo `2eb62ee` and Floci `27d72f1`. This version used Zig's global `smp_allocator` for retained store entries. The [memory tests](../MEMORY.md) led to a change after this run. The [original measurements](results-before-allocator.csv) are archived separately from the final build's measurements. All 800 timing rows passed validation, including 9,600,000 operations and 11,136,000 timed HTTP requests.

| Build | Artifact bytes | Median startup | Median peak RSS | Host busy range |
| --- | ---: | ---: | ---: | ---: |
| Zig ReleaseSafe | 1,459,976 | 2.08 ms | 6.46 MiB | 64.78–81.50% |
| Go | 9,945,250 | 3.21 ms | 88.96 MiB | 61.74–81.62% |
| Java JVM package without JDK | 86,537,776 | 1,895.60 ms | 601.73 MiB | 68.03–81.05% |
| Java native | 158,402,896 | 33.44 ms | 175.51 MiB | 63.31–76.65% |

| Compared with | Zig higher median throughput | Led all rounds | Lower median p95 | Lower median p99 | Throughput ratio range |
| --- | ---: | ---: | ---: | ---: | ---: |
| Go | 26/26 | 12/26 | 26/26 | 24/26 | 1.07–7.32× |
| Java JVM | 24/24 | 18/24 | 24/24 | 24/24 | 1.26–3.13× |
| Java native | 24/24 | 24/24 | 24/24 | 24/24 | 1.73–4.40× |

Go delivered lower median p99 latency on eight-client DynamoDB GetItem across 128 keys (1,023 µs compared with Zig's 1,046 µs) and single-client Lambda GetFunction (215 µs compared with Zig's 255 µs). Single-client GetFunction had the smallest throughput gap. The eight-client DynamoDB Query had the largest gap with Go. The [full methodology](../BENCHMARKS.md#what-the-workloads-measure) also describes the Java S3 Vectors exclusion.

Recompute this series from the repository root with `python3 bench/summary.py bench/results-before-allocator.csv 8`. To inspect each trial, run `python3 bench/explorer.py bench/results-before-allocator.csv /tmp/before.html --rounds 8` and open that file in a browser.

The SHA-256 of this Zig executable was `96126524f4c97a70a7e15541eb251b496edf8d6d088a37e3834a267554475aa2`.
