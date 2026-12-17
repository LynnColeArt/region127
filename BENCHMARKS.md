# Region 127, Flocigo and Floci benchmarks

The December 17, 2026 measurements describe ReleaseSafe `3f6db24` (the [v0.2.0](https://github.com/LynnColeArt/region127/releases/tag/v0.2.0) build, with durable S3 and EventBridge schedule work). They ran on the same shared desktop as the [December 13 study](#region-127-flocigo-and-floci-benchmarks-1), with `COUNT=12000` and six rounds per comparison. As there, the harness ran each server without a data directory, so the numbers exercise the request path with volatile storage. The committed raw matrix is [bench/results-0.2.0.csv](bench/results-0.2.0.csv) and the chart is [bench/comparison-0.2.0.svg](bench/comparison-0.2.0.svg).

**Zig led Go in 25 of 26 throughput medians and the JVM edition in 24 of 24.** The ReleaseSafe executable grew to 1.89 MiB, 80.1% smaller than the stripped Go executable, while the first successful request stayed at 2.31 ms with a 2.30 MiB initial RSS.

- **Consistency.** Zig beat Go in 145 of 156 paired runs and the JVM in 142 of 144. Host busy ranged from 64.51% to 82.67%. The S3 Vectors cases ran on Zig and Go only; the JVM returned 404 there, as in December.
- **Largest gap.** The eight-client DynamoDB query again favored Zig by 7.53× (21,457 versus 2,849 queries/s), in every round.
- **Closest result.** A single SQS client favored Go by 3% (0.97× median, 2,598 versus 2,684 cycles/s), with Go ahead in all six rounds — within the shared-host variation, as in December. With eight clients the cycle favored Zig by 1.16×.
- **Tail latency.** Zig had the lower median p50, p95 and p99 in every comparison, on this and the December study.
- **Sizes and memory.** Go measured 9.48 MiB (as in December); the JVM application stayed at 82.53 MiB. Zig's initial RSS was 2.30 MiB and its final RSS 8.60 MiB. The Java native edition was not rebuilt for 0.2.0; its December results remain recorded below.

| Compared with | Higher median throughput | Led every round | Faster paired runs | Lower p50 | Lower p95 | Lower p99 | Throughput ratio range |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Go | 25/26 | 19/26 | 145/156 | 25/26 | 26/26 | 26/26 | 0.97–7.53× |
| Java JVM | 24/24 | 22/24 | 142/144 | 24/24 | 24/24 | 24/24 | 1.11–2.92× |

| Build | Bytes | MiB | First successful request | Initial RSS | Final RSS | Peak RSS | Host busy range |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Zig | 1,978,008 | 1.89 | 2.31 ms | 2.30 MiB | 8.60 MiB | 8.84 MiB | 64.51–82.67% |
| Go | 9,945,250 | 9.48 | 3.37 ms | 9.22 MiB | 88.12 MiB | 88.87 MiB | 65.05–78.13% |
| Java JVM | 86,537,790 | 82.53 | 1,971.15 ms | 278.13 MiB | 550.63 MiB | 592.79 MiB | 68.43–81.15% |

![Throughput ratios and ranges of paired rounds for 0.2.0](bench/comparison-0.2.0.svg)

The dots show ratios of medians; each line spans the smallest to largest ratio from individual paired rounds; points near 1× deserve caution on this shared host. Reproduce with the commands in [Reproduce](#reproduce), plus the environment used here: the Zig, Go and Python caches redirected to writable directories and `GOFLAGS=-buildvcs=false`, and a resumable `BENCH_STATE`.

## December 13, 2026 measurements

The December 13, 2026 measurements predate the rename to Region 127. The comparisons describe the original binaries. See the [renamed build](#region-127-build-check) for the current executable size. The S3 workload ran against volatile storage; current builds persist S3 bodies under `-data-dir` by default (`-s3-volatile` restores the measured behavior), and the request path of the benchmark harness ran without a data directory, so the measured request handling is unchanged.

**Region 127 had the smallest artifact and the highest median throughput in every shared case on this machine.** The ReleaseSafe executable was 1.40 MiB, 85.3% smaller than the stripped Go executable. The JVM application was 82.53 MiB before adding a JDK. The native Java executable was 151.06 MiB. Both Java editions include many services outside the [Flocigo port](PARITY.md).

Across eight rounds, Zig led Go in **26 of 26** throughput medians and each Java build in **24 of 24**. The client checked each operation's result. Both Java builds returned HTTP 404 with `UnknownOperationException` for the vector bucket probe, so only Zig and Go ran the two S3 Vectors cases.

- **Largest gap with Go.** With eight clients querying eight DynamoDB items, Zig processed 21,060 queries/s and Go processed 2,763. Zig won all eight rounds, with a 7.62× ratio of medians. The JVM reached 16,675 queries/s and native Java reached 10,219.
- **Closest result.** A single SQS client completed 2,472 send, receive and delete cycles/s on Zig and 2,387 on Go. Each build won four of eight rounds. Zig's 3.5% median advantage is small relative to the observed variation.
- **Tail latency.** Zig had the lower median p95 in every comparison. Go had a slightly lower median p99 for eight clients reading a 1 KiB S3 object, 891 µs versus 894 µs. At that same load, Zig had a higher median throughput of 53,086 reads/s versus 39,887.
- **Consistency.** Zig beat Go in 189 of 208 individual case and round pairs. It beat the JVM in 185 of 192 and native Java in 192 of 192. The host was shared, and CPU utilization across the measured processes ranged from 61.73% to 84.39%. The results describe these implementations, workloads and builds.

In a separate [matched CPU target study](bench/TARGETS.md), both Zig and Go targeted x86-64-v2. Zig led 192 of 208 paired runs. The eight-client DynamoDB query still favored Zig by 7.20×. Single-client SQS was effectively tied, with Go winning six rounds despite a slightly higher Zig median.

[Open the interactive offline explorer](bench/explorer.html) to compare individual rounds, client counts, throughput, latency percentiles and memory. The [raw measurements](bench/results.csv) and [longer memory test](MEMORY.md) are available separately.

## Performance by workload

A case is one operation at one client count. A median win means Zig's median operations per second exceeded that build's median. The next column requires Zig to lead in all eight individual rounds. The “Faster paired runs” column counts each case and round separately, comparing the two processes from the same round. The latency columns count cases in which Zig had lower median per-round p50, p95 or p99 latency. No averages combine different workloads.

| Compared with | Higher median throughput | Led every round | Faster paired runs | Lower p50 | Lower p95 | Lower p99 | Throughput ratio range |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Go | 26/26 | 15/26 | 189/208 | 26/26 | 26/26 | 25/26 | 1.04–7.62× |
| Java JVM | 24/24 | 20/24 | 185/192 | 24/24 | 24/24 | 24/24 | 1.13–3.12× |
| Java native | 24/24 | 24/24 | 192/192 | 24/24 | 24/24 | 24/24 | 1.74–4.54× |

![Throughput ratios and ranges of paired rounds](bench/comparison.svg)

The dots show ratios of medians. Each line spans the smallest to largest ratio from individual paired rounds. These ranges only describe the observed runs. Points near 1× and ranges that cross 1× deserve caution on this shared host.

## Artifact size, readiness and resident memory

| Build | Bytes | MiB | First successful request | Initial RSS | Final RSS | Peak RSS | Host busy range |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Zig | 1,464,712 | 1.40 | 2.12 ms | 2.24 MiB | 7.11 MiB | 7.42 MiB | 65.25–84.39% |
| Go | 9,945,250 | 9.48 | 4.47 ms | 9.24 MiB | 88.28 MiB | 93.54 MiB | 61.73–77.62% |
| Java JVM | 86,537,795 | 82.53 | 1,833.73 ms | 287.54 MiB | 565.00 MiB | 603.14 MiB | 67.86–79.58% |
| Java native | 158,402,896 | 151.06 | 33.42 ms | 81.68 MiB | 125.11 MiB | 173.38 MiB | 65.21–76.99% |

Startup and memory are medians across 8 fresh processes per build. Zig and Go are stripped, statically linked executables. Java native is a stripped Mandrel executable linked to the host's `libc.so.6`. For the JVM build, the count includes 228 files in `target/quarkus-app`. The JDK is excluded. Floci ships many services outside the eight tested here. The Zig snapshot importer, load client and test suites are excluded from all server sizes.

## Throughput and latency

The [800 raw measurements](bench/results.csv) cover **9,600,000 timed operations** across **11,136,000 timed HTTP requests**. Each build cell shows median operations per second followed by the median p50 and p95 in microseconds. The CSV also contains p99. The ratios use the unrounded medians.

| Operation | Clients | Zig | Go | Java JVM | Java native | Zig / Go | Zig / Java JVM | Zig / Java native |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| S3.GET-1KiB | 1 | 14,659 (63.85 / 95.41) | 9,949 (92.25 / 136.71) | 6,880 (135.10 / 200.42) | 4,170 (222.88 / 317.18) | 1.47× | 2.13× | 3.52× |
| S3.GET-1KiB | 8 | 53,086 (99.48 / 370.53) | 39,887 (159.07 / 428.28) | 22,624 (261.85 / 813.71) | 14,009 (427.86 / 1,269.55) | 1.33× | 2.35× | 3.79× |
| S3.PUT-1KiB | 1 | 13,141 (69.23 / 107.38) | 9,530 (96.66 / 146.46) | 5,251 (175.96 / 264.20) | 3,660 (253.14 / 354.34) | 1.38× | 2.50× | 3.59× |
| S3.PUT-1KiB | 8 | 45,585 (121.61 / 436.33) | 32,502 (185.32 / 563.83) | 20,114 (315.59 / 785.59) | 13,206 (490.90 / 1,221.21) | 1.40× | 2.27× | 3.45× |
| S3.GET-64KiB | 1 | 8,880 (105.13 / 150.36) | 7,919 (116.11 / 179.08) | 5,620 (164.29 / 242.30) | 3,767 (248.80 / 351.64) | 1.12× | 1.58× | 2.36× |
| S3.GET-64KiB | 8 | 36,812 (158.06 / 498.29) | 26,225 (227.39 / 755.33) | 17,218 (338.24 / 1,152.70) | 11,199 (534.43 / 1,629.44) | 1.40× | 2.14× | 3.29× |
| DDB.GetItem-hot | 1 | 11,479 (81.84 / 117.19) | 7,903 (113.55 / 182.77) | 5,551 (169.19 / 238.98) | 3,343 (263.65 / 423.40) | 1.45× | 2.07× | 3.43× |
| DDB.GetItem-hot | 8 | 47,072 (115.40 / 421.41) | 27,816 (206.10 / 697.69) | 19,330 (326.36 / 864.87) | 12,261 (511.97 / 1,397.55) | 1.69× | 2.44× | 3.84× |
| DDB.GetItem-128 | 1 | 13,170 (70.62 / 105.73) | 8,243 (113.31 / 166.21) | 4,938 (179.91 / 289.41) | 3,413 (266.83 / 398.49) | 1.60× | 2.67× | 3.86× |
| DDB.GetItem-128 | 8 | 55,290 (106.85 / 321.73) | 25,276 (231.59 / 784.55) | 17,707 (337.75 / 1,022.42) | 12,345 (513.12 / 1,313.37) | 2.19× | 3.12× | 4.48× |
| DDB.PutItem-128 | 1 | 12,672 (74.17 / 106.73) | 8,949 (103.96 / 152.19) | 5,182 (173.74 / 268.49) | 3,395 (266.48 / 393.45) | 1.42× | 2.45× | 3.73× |
| DDB.PutItem-128 | 8 | 50,263 (118.25 / 352.13) | 30,165 (202.02 / 611.37) | 18,494 (327.12 / 938.38) | 12,246 (512.77 / 1,350.62) | 1.67× | 2.72× | 4.10× |
| DDB.Query-8 | 1 | 5,198 (182.75 / 256.51) | 1,905 (489.04 / 788.93) | 4,597 (199.75 / 299.67) | 2,982 (305.02 / 445.33) | 2.73× | 1.13× | 1.74× |
| DDB.Query-8 | 8 | 21,060 (287.76 / 790.81) | 2,763 (2,649.46 / 4,611.13) | 16,675 (379.28 / 1,023.44) | 10,219 (622.02 / 1,634.73) | 7.62× | 1.26× | 2.06× |
| Events.Pattern | 1 | 12,870 (73.19 / 104.38) | 7,705 (117.62 / 189.85) | 5,074 (175.95 / 288.53) | 3,580 (255.17 / 372.21) | 1.67× | 2.54× | 3.59× |
| Events.Pattern | 8 | 46,174 (120.90 / 415.85) | 21,921 (242.44 / 993.12) | 18,093 (343.58 / 958.22) | 12,873 (499.46 / 1,283.85) | 2.11× | 2.55× | 3.59× |
| Kinesis.Describe | 1 | 11,420 (80.73 / 117.36) | 7,742 (116.69 / 183.87) | 5,052 (181.06 / 279.71) | 3,381 (268.99 / 388.12) | 1.48× | 2.26× | 3.38× |
| Kinesis.Describe | 8 | 45,622 (113.97 / 432.46) | 26,294 (212.63 / 747.63) | 17,528 (350.25 / 1,053.54) | 10,059 (596.14 / 1,840.49) | 1.74× | 2.60× | 4.54× |
| States.Describe | 1 | 10,889 (85.15 / 127.46) | 2,464 (267.28 / 937.37) | 5,108 (179.48 / 266.78) | 3,396 (262.64 / 391.91) | 4.42× | 2.13× | 3.21× |
| States.Describe | 8 | 42,464 (128.11 / 452.58) | 8,568 (665.42 / 2,312.59) | 14,727 (402.91 / 1,281.80) | 10,855 (545.93 / 1,653.49) | 4.96× | 2.88× | 3.91× |
| Lambda.GetFunction | 1 | 10,490 (89.35 / 129.73) | 8,368 (108.51 / 169.51) | 5,524 (166.05 / 257.07) | 3,970 (235.26 / 324.02) | 1.25× | 1.90× | 2.64× |
| Lambda.GetFunction | 8 | 40,303 (133.00 / 501.74) | 30,698 (193.59 / 638.64) | 20,759 (285.85 / 870.62) | 12,859 (471.44 / 1,418.14) | 1.31× | 1.94× | 3.13× |
| SQS.Cycle | 1 | 2,472 (379.53 / 549.51) | 2,387 (380.05 / 615.26) | 1,555 (572.79 / 993.53) | 1,108 (806.20 / 1,467.28) | 1.04× | 1.59× | 2.23× |
| SQS.Cycle | 8 | 8,811 (718.54 / 1,930.70) | 7,424 (852.47 / 2,294.98) | 4,771 (1,351.69 / 3,546.67) | 3,849 (1,769.63 / 3,863.25) | 1.19× | 1.85× | 2.29× |
| Vectors.Search-64 | 1 | 9,789 (96.80 / 138.96) | 6,320 (145.33 / 222.27) | — | — | 1.55× | — | — |
| Vectors.Search-64 | 8 | 38,798 (144.58 / 470.55) | 21,536 (274.84 / 898.62) | — | — | 1.80× | — | — |

## Test environment

Measurements were taken on December 13, 2026 on a shared Linux 7.0.0-44-generic x86-64 desktop with an AMD Ryzen 5 5600X, six cores and twelve hardware threads. The harness used Python 3.12.3. The process order was a balanced Latin square repeated twice. Each build ran twice at each position and immediately followed every other build twice. The scheduler was free to assign cores. Other applications were active throughout.

| Server | Source | Build |
| --- | --- | --- |
| Region 127 | `e77f7de66faff3bde40336485cae5852b3cb3461` | Zig 0.16.0 ReleaseSafe, stripped, host CPU |
| [Flocigo](https://github.com/LynnColeArt/flocigo) | [Local revision](README.md#compare-with-flocigo) `2eb62ee` | Go 1.26.4, `CGO_ENABLED=0`, `GOAMD64=v1`, `-trimpath -ldflags="-s -w"` |
| Floci JVM | [`27d72f1`](https://github.com/floci-io/floci/tree/27d72f119c377bf716e0bcae5c0bdf304236737d), 1.5.18 | Maven wrapper, Quarkus application, Temurin 26.0.2.1+1 |
| Floci native | Same Java source | Mandrel 24.2.2.0-Final, OpenJDK 24.0.2+12, `-march=x86-64-v2` |

The [matched CPU target study](bench/TARGETS.md) repeats the Zig and Go comparison with both set to x86-64-v2. The [earlier six-round study](bench/JVM.md) used a previous Zig build and just the JVM edition of Floci. The [previous four-way study](bench/BEFORE.md) ran before the [memory stress test](MEMORY.md) led to a dedicated allocator for retained state. Each series is reported separately.

<details>
<summary>Executable SHA-256 digests for the four-way study</summary>

```text
048fa11eeb885956ab666f7070dd6c28d6aa7855316a3a59c48877b66c7eff5a  flocizig
5df34aedfb126b9550408378876d6ebaa8236a1f76f747f4d1960e767637fc14  flocigo
cbbdf0392b441bea441abcafcbbc20478931250739eb0fed1bc894b5ccdcbd6e  floci-native
28bf505ad9eb719ee838ba861779e15abe361584f61d8a99ff683007d1f42ffe  load
```

</details>

### Interrupted trials

The launcher received a termination signal during the second round's native Java run and again during the sixth round's Zig run. The cause is unknown. Each server run is an independent process with fresh state and warmup. Only those two unfinished processes restarted, at their original positions in the schedule. Neither had produced a complete batch of rows.

The original 176 rows from the first seven completed processes match the recovered CSV byte for byte. All 22 completed process files at the second interruption retained their SHA-256 digests. The harness reused the archived runner and application directory and checked the executable and driver hashes. The final matrix contains one complete result for every scheduled case in all eight rounds. It includes every completed trial.

As a sensitivity check, using only rounds 1, 3, 4, 5, 7 and 8 gave the same 26 Go and 24 Java median wins, with 141 of 156 individual wins against Go. This subset omits one process order and is less balanced. Splitting the full data into the two balanced four-round blocks shows why a narrow lead needs care. Go led the single-client 64 KiB S3 read by 0.14% in the first block and led the single-client SQS cycle by 4.5% in the second. Zig led the other 25 Go comparisons in each block.

## What the workloads measure

The [Go client](bench/load.go) issues closed-loop HTTP/1.1 requests on IPv4 loopback. Each worker owns one persistent connection and waits for the previous response before sending another request. The servers run sequentially. Each starts with empty state in a temporary directory. Java uses Quarkus memory storage with logging at WARN. Go and Zig use their default in-memory modes. All use unsigned requests. The tests include client work, HTTP parsing, body reads and validation in the measured time. Instrumentation, server and client share the host.

| Workload | Setup and checks |
| --- | --- |
| S3 GET | Read one 1 KiB or 64 KiB object. Compare every byte. |
| S3 PUT | Overwrite the same 1 KiB key. Check every status and read back the bytes after each phase. |
| DynamoDB GetItem | Read one hot item or cycle over 128 keys. Decode each reply and check the primary key and stored string. |
| DynamoDB PutItem | Alternate two values across 128 keys. Verify the final version of every touched key after each phase. |
| DynamoDB Query | Request the first eight items of a 32-row partition inserted in reverse order. Check the count, numeric ordering and row contents. |
| EventBridge | Alternate matches and misses in a nested event pattern. Check the boolean in the build's wire format. |
| Kinesis | Describe an active one-shard stream and check the stream and shard identities. |
| Step Functions | Describe a state machine, decode its definition and check its StartAt and Succeed state. |
| Lambda | GetFunction metadata for a small inline ZIP. The timed request does not invoke a handler or start a container. |
| SQS | Send, receive and delete one message per operation. A worker uses its own queue and verifies the returned message ID, body, receipt and delete acknowledgement. |
| S3 Vectors | Search 64 vectors of 16 float32 components for five nearest neighbors by Euclidean distance. Validate each key and distance. |

The [storage fixtures](bench/storage.go) and [other service fixtures](bench/services.go) use Flocigo's service paths on Go and Zig. Java receives the corresponding operations at its own routes. `TestEventPattern` uses JSON 1.1. Java's different field name and text-encoded Step Functions definition are handled in the client. The driver fails on a bad status or unexpected result. After timing, the harness checks for the HTTP 404 `UnknownOperationException` from Java's `S3Vectors.CreateVectorBucket`. The missing workload is excluded from Java comparisons.

Each server starts once per round. Each workload gets 24,000 untimed operations with eight clients, followed by 12,000 timed operations at each client count. Every worker connects and performs one extra untimed operation before its phase. Client-count order alternates by round. The first common workload rotates by four positions per round. Vector search runs last on Zig and Go. SQS uses three HTTP requests per operation. Setup, warmup, connection preparation, read-back checks and the vector probe are excluded from the timed counts.

Startup is wall time from launching the process to completing the first S3 CreateBucket, with a 1 ms pause between refused loopback connections. This includes the first HTTP request and scheduling delays. Linux `/proc/PID/status` supplies resident memory after readiness and after the workload, plus the process high-water mark. These are process readings in KiB, converted to MiB in the table. Java has the shorter workload list. No attempt was made to equalize garbage collection, tune the JVM heap or flush the filesystem cache.

Host utilization samples the change in `/proc/stat` over each driver's lifetime, treating idle and I/O wait as idle. This includes the client, server and other workloads. Pairing by round helps show sensitivity to changing load. Servers within a round run at different times, so paired samples do not see exactly the same contention.

## Region 127 build check

On December 14, 2026, the host-target ReleaseSafe build of `region127` at `66e206d` was **1,466,120 bytes (1.40 MiB)**, up 1,408 bytes from the measured binary. Both benchmark scripts rebuilt it from clean Git archives. Each copy matched the local executable byte for byte, with SHA-256 `6b94316d68b181bc98a1cf3eeef6a03f8db1999b7bb8add8f24b0db759a04c5e`.

A single round with `COUNT=128` verified 9,728 operations against Zig, Go and the JVM, plus 13,312 in the CPU target comparison. Replaying each checkpoint reproduced its CSV exactly. These short runs checked the launchers and workloads. The performance tables above use only the original eight rounds.

## Reproduce

To verify the recorded results without rebuilding the servers, run these commands from the Region 127 project root. The tests check that the tables, chart and offline data match the CSV files.

```sh
python3 bench/test_bench.py
python3 bench/summary.py bench/results.csv 8
python3 bench/targets.py bench/results-targets.csv --rounds 8
```

For new measurements, run from the `region127` directory with the three repositories side by side. `FLOCIGO` and `FLOCI` can override the Go and Java paths. The benchmark uses `git archive` at each repository's HEAD. Commit local changes you want included before running it. Use a fresh output filename. Shell redirection creates it before validation finishes.

For the three-way comparison, use Zig 0.16.0, Go 1.26.4, Python 3.12, Git, tar and a JDK capable of building Floci. Its Maven wrapper resolves the dependencies.

```sh
COUNT=12000 ROUNDS=6 bench/compare.sh > /tmp/region127-three.csv
python3 bench/summary.py /tmp/region127-three.csv 6
```

For a four-way comparison, also install [Mandrel 24.2.2.0-Final](https://github.com/graalvm/mandrel/releases/tag/mandrel-24.2.2.0-Final) for Linux amd64. The native build script uses the [Floci release profile](https://github.com/floci-io/floci/blob/27d72f119c377bf716e0bcae5c0bdf304236737d/.github/workflows/release.yml), `-march=x86-64-v2` and limits for compiler parallelism and heap size. Set `JAVA_HOME` only for that build so the JVM comparison still uses the regular JDK. The output directory must be new. The comparison checks that its recorded source revision matches the Java checkout.

```sh
JAVA_HOME=/path/to/mandrel-24 bench/build-native.sh /tmp/floci-native
FLOCI_NATIVE_DIR=/tmp/floci-native COUNT=12000 ROUNDS=8 bench/compare.sh > /tmp/region127-four.csv
python3 bench/summary.py /tmp/region127-four.csv 8
python3 bench/chart.py /tmp/region127-four.csv 8 > /tmp/region127-four.svg
python3 bench/explorer.py /tmp/region127-four.csv /tmp/region127-four.html --rounds 8
```

For a short functional check set `COUNT=128 ROUNDS=1`. The count must be a multiple of eight. The [runner](bench/run.py) reports build and progress information on standard error. The [summary script](bench/summary.py) rejects missing or duplicated trials, invalid request totals and inconsistent process measurements. Only a validated matrix goes to standard output.

### Resume an interrupted benchmark

Set `BENCH_STATE` to a new, private directory before starting either benchmark. This option keeps the build archives, executables and a checkpoint for each complete server process. By default both launchers use temporary directories.

```sh
state=$(mktemp -d)/comparison
BENCH_STATE="$state" FLOCI_NATIVE_DIR=/tmp/floci-native COUNT=12000 ROUNDS=8 \
    bench/compare.sh > /tmp/region127-four.csv
```

After an interruption during measurement, use the saved script and a fresh output file. The directory must remain in place. Keep the native build available at its original path.

```sh
python3 "$state/zig/bench/checkpoint.py" "$state" > /tmp/region127-recovered.csv
python3 bench/summary.py /tmp/region127-recovered.csv 8
```

The [checkpoint reader](bench/checkpoint.py) verifies the driver, server artifacts, JVM version where applicable and run script. It rejects incomplete blocks, gaps and mismatched measurements. It starts a fresh server for the first unfinished process, keeps the original order and emits a CSV after all blocks validate. An already complete run can be exported again with the same command. For `bench/targets.sh`, use `python3 bench/targets.py /tmp/region127-recovered.csv --rounds 8` for the final readout.
