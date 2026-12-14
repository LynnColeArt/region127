# Does the CPU target change the result?

**The largest Zig gains persisted when both builds targeted x86-64-v2.** In this eight-round comparison on December 13, 2026, Zig v2 had higher median throughput in 26 of 26 cases and won 192 of 208 individual pairs against Go v2. It led every round in 18 cases. One case was too close to call.

- An eight-client DynamoDB query returned eight items per operation. Zig v2 processed 19,791 queries/s, versus 2,747 for Go v2. The ratio of medians was 7.20×, with all eight paired ratios between 5.71× and 8.80×.
- For one SQS client, Zig v2 handled 2,481 cycles/s and Go v2 handled 2,477. The 0.17% difference rounds to 1.00× in the table. Go won six of eight rounds. Dividing the two medians barely favors Zig, while the median of the eight individual Zig / Go ratios is 0.96×. These results support treating this case as a tie.
- Zig v2 had lower median p95 in every case. It had lower median p99 in 25 cases. Go v2 had lower p99 with eight Lambda GetFunction clients, 1,049 µs versus 1,093 µs.
- Zig v2 was 85.3% smaller than Go v2. The CPU change reduced the Zig executable by 5,824 bytes and the Go executable by 4,096 bytes.

The original host-target Zig and Go v1 builds ran again as controls. Their hashes matched those in the main study. Neither language had a case in which its v2 build beat its default in all eight rounds. The machine was shared, with CPU utilization ranging from 61.96% to 89.26%. A small difference between compiler targets may reflect changes in background load.

All 32 server processes completed without interruption. The [832 raw measurements](results-targets.csv) passed matrix validation. Exporting the saved checkpoints again reproduced the CSV byte for byte.

## Experimental design

The [main comparison](../BENCHMARKS.md) uses each project's default CPU target on this AMD Ryzen 5 5600X. The follow-up changes the compiler target and runs the original targets again in the same series. This measures how sensitive the result is to that build decision.

| Server | Build | SHA-256 |
| --- | --- | --- |
| Zig host | Zig 0.16.0 ReleaseSafe with the host CPU | `048fa11eeb885956ab666f7070dd6c28d6aa7855316a3a59c48877b66c7eff5a` |
| Go v1 | Go 1.26.4 with `GOAMD64=v1` | `5df34aedfb126b9550408378876d6ebaa8236a1f76f747f4d1960e767637fc14` |
| Zig v2 | Zig 0.16.0 ReleaseSafe with `-Dcpu=x86_64_v2` | `42528830c3347d1c982ccc795d2ccd6b2ca16d199eec535c178af77bb41e296d` |
| Go v2 | Go 1.26.4 with `GOAMD64=v2` | `a2d36deb8fccc2e10b4d365f29a79253ac2737adb4ac6e1f713e519a2c98c3b3` |

The server code and load driver were unchanged from the main series. The archived [Region 127](../README.md) source predates the rename. We used revision `cfb734b571d1a013aad1923afd4c9547532d6ea5`, which added checkpointing to the benchmark tools. Flocigo was built from `2eb62ee5a431f1f70d9e396943ccca71ad84b13b`. Both v2 executables also passed the [paired HTTP checks](../PARITY.md) with the same 2,049 matches and 18 deliberate DynamoDB differences. All 43 Zig tests passed on the v2 target.

The [runner](targets.py) used the same schedules, client code, loopback connections, workload checks, warmup and case sizes as the [four-way comparison](../BENCHMARKS.md#what-the-workloads-measure). Each variant occupied each process position twice. This time all four servers supported S3 Vectors. Unrelated work continued on the host. Matching the instruction set leaves differences in implementation, compiler optimizations and runtime CPU dispatch.

## Reproduce

On an x86-64-v2 capable Linux machine, keep Flocigo in the sibling directory or set `FLOCIGO` to its repository path. Run from the Region 127 project root.

```sh
COUNT=12000 ROUNDS=8 bench/targets.sh > /tmp/region127-targets.csv
python3 bench/targets.py /tmp/region127-targets.csv --rounds 8
```

Set `BENCH_STATE` to a new directory for [resumable measurements](../BENCHMARKS.md#resume-an-interrupted-benchmark). Recompute the tables below with `python3 bench/targets.py bench/results-targets.csv --rounds 8`.

## Measurements

Across 8 rounds, the driver validated 9,984,000 operations and 11,520,000 timed requests.

| Target | Bytes | Startup | Peak RSS | Host busy range |
| --- | ---: | ---: | ---: | ---: |
| Zig host | 1,464,712 | 2.14 ms | 7.36 MiB | 64.82–89.26% |
| Go v1 | 9,945,250 | 4.28 ms | 89.75 MiB | 66.73–76.15% |
| Zig v2 | 1,458,888 | 2.01 ms | 7.30 MiB | 70.17–78.64% |
| Go v2 | 9,941,154 | 4.42 ms | 88.82 MiB | 61.96–77.51% |

| Throughput comparison | Higher median | Led all rounds | Faster paired runs | Lower p95 | Range of ratios |
| --- | ---: | ---: | ---: | ---: | ---: |
| Zig host / Go v1 | 26/26 | 9/26 | 179/208 | 24/26 | 1.04–7.46× |
| Zig v2 / Go v2 | 26/26 | 18/26 | 192/208 | 26/26 | 1.00–7.20× |
| Zig v2 / Zig host | 19/26 | 0/26 | 116/208 | 19/26 | 0.90–1.36× |
| Go v2 / Go v1 | 11/26 | 0/26 | 92/208 | 10/26 | 0.79–1.09× |

Throughput is in operations per second. Each build column shows a median. The ratios use unrounded values. Wins count individual rounds in which Zig v2 beat Go v2.

| Operation | Clients | Zig host | Go v1 | Zig v2 | Go v2 | Host / v1 | v2 / v2 | Wins |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| S3.GET-1KiB | 1 | 13,162 | 10,115 | 14,176 | 9,395 | 1.30× | 1.51× | 8/8 |
| S3.GET-1KiB | 8 | 50,341 | 38,216 | 54,338 | 30,193 | 1.32× | 1.80× | 8/8 |
| S3.PUT-1KiB | 1 | 12,510 | 9,150 | 12,757 | 9,517 | 1.37× | 1.34× | 8/8 |
| S3.PUT-1KiB | 8 | 46,262 | 36,916 | 50,508 | 36,174 | 1.25× | 1.40× | 6/8 |
| S3.GET-64KiB | 1 | 8,732 | 8,380 | 9,535 | 8,409 | 1.04× | 1.13× | 6/8 |
| S3.GET-64KiB | 8 | 27,821 | 26,396 | 37,933 | 26,497 | 1.05× | 1.43× | 8/8 |
| DDB.GetItem-hot | 1 | 11,083 | 8,735 | 12,941 | 7,770 | 1.27× | 1.67× | 8/8 |
| DDB.GetItem-hot | 8 | 41,272 | 35,306 | 52,421 | 28,171 | 1.17× | 1.86× | 7/8 |
| DDB.GetItem-128 | 1 | 11,206 | 8,389 | 11,899 | 8,344 | 1.34× | 1.43× | 8/8 |
| DDB.GetItem-128 | 8 | 46,805 | 30,371 | 49,055 | 32,823 | 1.54× | 1.49× | 6/8 |
| DDB.PutItem-128 | 1 | 12,649 | 8,575 | 13,390 | 7,942 | 1.47× | 1.69× | 8/8 |
| DDB.PutItem-128 | 8 | 43,476 | 29,631 | 48,365 | 28,545 | 1.47× | 1.69× | 8/8 |
| DDB.Query-8 | 1 | 5,167 | 1,955 | 4,883 | 1,938 | 2.64× | 2.52× | 8/8 |
| DDB.Query-8 | 8 | 20,782 | 2,787 | 19,791 | 2,747 | 7.46× | 7.20× | 8/8 |
| Events.Pattern | 1 | 12,139 | 7,911 | 11,701 | 7,747 | 1.53× | 1.51× | 8/8 |
| Events.Pattern | 8 | 41,864 | 26,290 | 44,841 | 23,292 | 1.59× | 1.93× | 8/8 |
| Kinesis.Describe | 1 | 11,229 | 8,107 | 11,401 | 8,444 | 1.39× | 1.35× | 8/8 |
| Kinesis.Describe | 8 | 40,640 | 32,480 | 43,855 | 29,252 | 1.25× | 1.50× | 8/8 |
| States.Describe | 1 | 11,187 | 2,648 | 10,532 | 2,579 | 4.22× | 4.08× | 8/8 |
| States.Describe | 8 | 42,156 | 7,732 | 48,125 | 8,155 | 5.45× | 5.90× | 8/8 |
| Lambda.GetFunction | 1 | 10,820 | 8,748 | 10,561 | 9,020 | 1.24× | 1.17× | 7/8 |
| Lambda.GetFunction | 8 | 47,965 | 34,868 | 43,054 | 34,113 | 1.38× | 1.26× | 7/8 |
| SQS.Cycle | 1 | 2,502 | 2,378 | 2,481 | 2,477 | 1.05× | 1.00× | 2/8 |
| SQS.Cycle | 8 | 8,479 | 7,118 | 10,347 | 7,419 | 1.19× | 1.39× | 7/8 |
| Vectors.Search-64 | 1 | 9,772 | 6,628 | 10,267 | 6,867 | 1.47× | 1.50× | 8/8 |
| Vectors.Search-64 | 8 | 33,478 | 22,646 | 40,088 | 24,751 | 1.48× | 1.62× | 8/8 |
